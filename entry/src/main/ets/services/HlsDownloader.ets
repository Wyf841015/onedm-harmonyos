/**
 * HLS（m3u8）下载器（原创实现）
 * 复刻原 1DM 的 HLS 逻辑：解析播放列表（支持主播放列表自动选最高码率变体）、
 * 并发拉取 TS 分片、AES-128-CBC 解密、按顺序合并成一个 .ts 文件。
 *
 * r154（1DM 的做法）：分片地址是签过名、有时效的，旧清单里的地址过期后分片就 403。
 * 原 1DM 把会话（Cookie/Referer/UA）和清单地址（initial_url）都存进任务，下载引擎
 * 拿着这套会话重新拉清单，拿到新签名的分片地址接着下。r154 照做：续传时和分片 403 时，
 * 用任务存的会话重拉一次清单（task.url），新地址替换旧地址再续下；重拉失败才退回旧清单。
 * 之前“用嗅探到的清单正文、永不重拉”是绕路：链接过期后重试的还是旧地址，死循环 403。
 *
 * r513（用户定，2026-12-05 真机日志驱动）：带嗅探清单正文的任务规则反转——
 * playlistText 非空时以正文为准，初次运行、续传、失败重试都不再重拉清单：
 * 那次日志里正文已在手，重拉清单反而被只认浏览器会话的 CDN 403、导航取流
 * 回空正文，任务被误判「播放列表为空」而死。没有正文的任务维持 r154 刷新
 * 路径不变。带正文任务若首批分片在 Aria2 与原生两条通道都吃 403，剩余分片
 * 整段切浏览器上下文通道（browserOnlyTasks），不再逐片试错。另：fetchPlaylistText
 * 改为“空正文不算成功”，任一通道返回空正文都继续下一级通道，不再短路
 * 整条兜底链后误报「播放列表为空」。
 *
 * r514（用户授权试做，2026-12-05）：在清单链与分片链各插一级「原生+会话头」，
 * 验证「CDN 拒直连只是缺浏览器会话」这一假设。会话头 = 实时 Cookie（来源页域
 * 与目标域都现取现合并；headersFor 只实时刷目标域，来源页域用的是入队时的
 * 快照，会话轮换后就是旧的）+ 任务 Referer（来源页地址）+ 浏览器实际 UA。
 * 清单链插在原生之后、导航取流之前；分片链插在 Aria2 失败后的兜底链里
 * （WebView 优先路之后、原生重试之前），取到分片就打 sessionNativeTasks
 * 标记，后续分片整批直走该通道、跳过 Aria2；该通道报错即摘标记、落回既有
 * 链路（r513 行为不变）。这一级成了，这类任务就不再依赖 WebView，应用后台
 * 也能下；若仍 403，下一个嫌疑是 TLS 指纹（原生栈与浏览器不同，应用层改不了）。
 * Cookie 的值绝不进日志，只记条数与结果状态。
 *
 * r516（用户授权，2026-12-05）：两件事。①修 r513 浏览器通道「前台只到约
 * 2.1MB 就无声卡死」：根因是 WebView 下载靠隐藏 iframe 导航触发，而 jd60
 * 分片伪装的 .css/.svg/.webp/.xml/.json 都是浏览器可直接显示的类型——
 * 导航只是把内容显示在 iframe 里、根本不产生下载，onBeforeDownload 永不
 * 触发、承诺只能等满 90 秒超时（10:50 日志：同批 6 片只有 .woff 的一片
 * 秒完，其余 5 片整齐 +90s 超时）；放大器是浏览器链逐片串行三级 90 秒
 * 量级超时 + 整批等最慢一片结算、结算前不写盘。修法在 WebViewDownloader
 * （未触发 30 秒看门狗 + 同 URL 复用补链 reject），链内各级加耗时日志，
 * 不再有无声等待。②浏览器上下文链新增第一级「被动旁听抄分片」
 * （CdpPassiveSniffer）：不发任何新请求，旁听播放器自己发出的分片响应
 * 并用 CDP getResponseBody 抄体落盘，定点跳播扫掠逼播放器取全程；仅
 * browserOnly 任务启用，失败干净降级到原有各级（WebView 下载 → CDP
 * 合成 → WebView fetch），原有行为一概不变。
 *
 * r527（真机诊断，用户批准）：1DM+ 自发请求能过 surrit 门禁、原生请求却
 * 403，差异待定位。探针本体在 CdpPassiveSniffer 会话内（捕获播放器真实
 * 请求头后跑 P0–P5 单变量电池）；本文件只在 fetchSegmentViaPassiveSniff
 * 建会话时，把现行「原生+会话头」口径（sessionHeadersFor）中的身份三件
 * （User-Agent+Referer+Cookie）算好作 P0 基线随 startSession 交过去。
 * 本文件其余行为零改动；诊断定位后探针可整体拆除。
 *
 * r532（用户选定串行版，2026-12-09）：r531 真机定论门禁判据＝TLS 指纹
 * （P7 uTLS-Chrome 直拉 200、原生七画像全 403）后，把 r530 的指纹探针
 * 通道扶正为正式下载级「uTLS 直拉」：browserOnly 任务在进入浏览器链
 * （旁听等）之前，整批分片先逐片串行经 libfetcher.so（Chrome_152 指纹、
 * 只带会话头三件）直拉落盘，落盘/进度/续传/合并与浏览器链完全同口径
 * （本级只产 ArrayBuffer，下游一行不改）。本级累计 3 片失败即整级放弃、
 * 回落既有浏览器链继续，不判死任务（jd60 那种 uTLS 也 403 的站靠此
 * 回落）；BYTERANGE 分片不走本级（FetchToFile 不带 Range），同旁听口径
 * 直接判死本级。并行版按用户决定不做。
 *
 * r533（用户拍板「上4路」，2026-12-09）：r532 串行版真机初验通过
 * （首片 702ms、50 片速率 92.3 片/分、零失败）后，本级改为 4 路工人池：
 * 对本批待拉分片维持最多 UTLS_CONCURRENCY 个在途 utlsFetchToFile，
 * 任一落定立即补下一片；结果仍按分片序号回收进 settledBufs/settledErrs，
 * 写盘/进度/限速/放弃回落口径与串行版逐项一致，唯一差异就是并发调度。
 *
 * r534（用户拍板「uTLS 提前」，2026-12-09）：r532 真机日志定性——任务
 * 21:41:50 打标完成，uTLS 却直到 21:45:27 才上场：打标所在那一批的
 * 兜底尾巴（fetchSegmentAfterAria2）先开了旁听会话、整批在旁听里干等
 * 207 秒 0/4 收场，下一批进 fetchBatchSettled 的 browserOnly 分支才轮到
 * uTLS。修法只是顺序重排，各通道本体不动：①已打标任务的分片在单片
 * 路径（fetchSegment、fetchSegmentAfterAria2 尾巴）也先走 uTLS（与批量
 * 池共用计数/判死小函数），不再直奔浏览器链；②旁听启动门——已打标
 * 任务只有 uTLS 级已判死后，浏览器链/尾巴里的旁听级才许启动会话
 * （判死标记本进程内不撤销，无复活热循环）；③已打标任务的清单获取
 * （fetchPlaylistText 漏斗：主清单/变体/刷新）在现行链之前先试 uTLS
 * （fetchPlaylistViaUtls，落盘读文本、头与分片同源），失败立即回落
 * 现行链一字不改。未打标任务与普通任务的全部路径不变。
 *
 * r535（真机日志 onedm-log-20261209-222322 驱动，2026-12-09）：四件事。
 * ①证书间歇失败兜底：Go 客户端自有 DNS 会落到无目标域证书的坏 CDN 边缘
 * （surrit 边缘回金山云证书、x509 校验全灭），libfetcher 的 Fetch/
 * FetchToFile 遇 x509 校验错误自动以跳过校验重试一次、结果文本加
 * CERT_RELAXED 行；本文件在分片级/清单级解析该行、每任务首次放宽打一行
 * 明示日志。②uTLS 死亡分级：只有带 HTTP 状态的失败（403 等门禁实答，
 * UtlsSegmentError.status>0）才计入 3 片判死；无状态传输错误（证书已由
 * Go 侧兜底、DNS/超时/连接类）只回落该片、不计判死——222322 日志里证书
 * 错误与 403 同罪，uTLS 级 1 秒被判死、任务随即死于 WEBVIEW_DETACHED。
 * ③立即打标：原生重试循环里 Aria2+原生双 403 且证据门过时当场打标跳出
 * 循环（同批兄弟分片见已打标也直接跳出），不再先睡满退避 30+60+90 秒；
 * 证据门不过（可能只是限速）才走原有慢速退避。④打标持久化：browserOnly
 * 标记落盘到任务输出目录的 .hls_browser_only_marks.json（HlsDownloader
 * 自管旁路文件——hlsDoneSegments 的载体是 DownloadStore 的任务记录，
 * 红线文件不动），start() 起步恢复、下载完成/任务删除时清理，应用重启
 * 后已打标任务直接按 r534 顺序起步。
 *
 * r539（真机日志 onedm-log-20261210-000631 驱动，2026-12-10）：jd60 类
 * 「浏览器门」CDN 的整条体验提速，两大件。①热身后直拉接管（实验性、
 * 探针门控）：同轮旁听会话内探针电池对 jd60 第 0 片 P1（播放器头全量
 * 复刻）与 P7（uTLS 指纹）双双 200、而会话前的独立 uTLS 级 403 判死
 * ——「播放器热身后/头带对后直拉放行」假设自此有实测抓手。机制：探针
 * 电池跑完把结论存进 CdpPassiveSniffer 的静态结论表，本类在已打标/
 * host 标记任务的批次边界判读：P7 2xx 走 uTLS 接管（配方与 P7 探针
 * 逐项同口径）、否则 P1 2xx 走原生接管（头表 = P1 复刻表逐字），剩余
 * 分片切给该路线 4 路并发，旁听会话当场收尾；接管失败按 r535 同款
 * 死亡分级累计（带 HTTP 状态才计数、满 3 判死），判死即整段退回旁听
 * 续抄（已下集合共用 hlsDoneSegments，不重不丢）。探针不过则什么都
 * 不变、纯旁听走完。结论只是一片一刻的实测，不当定论写死。
 * ②启动提速：打标改「任务级 + host 级」双层——markBrowserOnlyTask
 * 同刻把清单/分片 host 记进全局 BrowserGateHosts（filesDir 落盘）；
 * 新任务清单 host 命中 host 标 → 跳过抓取期清单探测、跳过 Aria2/原生
 * 两级与独立 uTLS 级（未热身必 403、白撞），直入旁听热身 + 探针流程
 * （hostGateTasks，只改入口顺序，任务照常在本轮挣自己的任务级标记）。
 * 抓取侧（BrowserLite）对命中 host 标的清单候选同样跳过 HEAD/Range
 * 探测与原生试拉。
 * （r555 修订：host 标的写入资格收紧——不再由任务级打标沉淀，只认
 * 探针电池实证；落盘任务标恢复改走复核；普通任务补抓直通优先。
 * 本段余下内容是 r539 当时的机制描述，命中后的用法不变。）
 *
 * 3.1.80 起：
 * - 输出文件每次开始都 TRUNC，并把 downloadedSize 归零：之前注释写着“先清空”但没截断，
 *   暂停后恢复会留下上次的尾巴，进度还会累加成 200%；
 * - 不支持的加密方式直接报错，不再静默产出坏文件；
 *   r186 起支持 AES-256（密钥 32 字节）和媒体分片 #EXT-X-BYTERANGE（按区间拉取）；
 *   r188 M-31 起支持 SAMPLE-AES：fMP4 分片按样本 AES-128-CTR 解密（moof/trun 定位样本，
 *   senc 有则按子样本，未指定 IV 时用分片序号；每样本 IV = 分片 IV + 样本序号）。
 *   r189 M-31 起支持 TS 的 SAMPLE-AES：188 字节 TS 包解析 PES，PES 头后载荷 AES-128-CTR 解密，
 *   IV = 分片 IV + PES 包序号（每 PID 各自计数）；IV 按 PES 包递增是假设，待 Mux 测试流真机验证。
 * - 清单正文不是 m3u8（被 CDN 换成 HTML 错误页）时明确报错；
 * - 分片并发数跟随设置里的 maxThreads。
 * r61 起支持 fMP4：清单里有 #EXT-X-MAP 时，先拉初始化分片写到文件头，再依次写媒体分片，
 * 拼出来就是一个能播的 MP4（成品改叫 .mp4）。MAP 自带 BYTERANGE 时按区间拉取。
 */
import fs from '@ohos.file.fs';
import util from '@ohos.util';
import cryptoFramework from '@ohos.security.cryptoFramework';
import { DownloadTaskInfo } from '../models/DownloadTask';
import { DownloadStore } from './DownloadStore';
import { TempDirs } from './TempDirs';
import { SettingsStore, DEFAULT_USER_AGENT } from './SettingsStore';
import { SpeedLimiter } from './SpeedLimiter';
import webview from '@ohos.web.webview';
import { HttpClient, isWebViewUnavailableError, makeWebViewUnavailableError, ERR_WEBVIEW_UNAVAILABLE, ERR_WEBVIEW_DETACHED } from '../utils/HttpClient';
import { WebViewFetcher } from './WebViewFetcher';
import { WebViewDownloader } from './WebViewDownloader';
// r536：NavWebFetcher 的 import 已随导航取流级摘除一并去掉（本体保留未删）。
import { CdpFetcher } from './CdpFetcher';
import { CdpPassiveSniffer, PassiveSegmentInfo, DiagTakeoverVerdict, SniffWaitSnapshot } from './CdpPassiveSniffer';
import { BrowserGateHosts } from './BrowserGateHosts';
import { SniffHost } from './SniffHost';
import { MediaConverter } from './MediaConverter';
import { resolveUrl, sameSiteUrl, hostnameOf } from '../utils/UrlUtils';
import { readFullyExact, writeFully, writeTextFully } from '../utils/FsIo';
import { logInfo, logWarn, redactUrlForLog } from '../utils/Logger';

/** 一个 HLS 分片 */
class HlsSegment {
  /** 分片地址（绝对） */
  uri: string = '';
  /** 分片时长（秒） */
  duration: number = 0;
  /** 加密密钥地址（绝对），空表示不加密 */
  keyUri: string = '';
  /** 加密 IV（十六进制），空表示用分片序号 */
  keyIv: string = '';
  /** r188 M-31：加密方式：''=不加密，'AES-128' / 'AES-256' / 'SAMPLE-AES' */
  keyMethod: string = '';
  /** 分片在播放列表中的序号（从 0 开始） */
  index: number = 0;
  /** r186 M-32：#EXT-X-BYTERANGE 区间（"长度@偏移"，空 = 整文件就是一个分片） */
  byteRange: string = '';
}

/** r589：#EXT-X-BYTERANGE 显式区间（start 起点字节，length 长度字节）。
 * 路由判定统一走 parseByteRangeSpec，不再散落 split。 */
interface ByteRangeSpec {
  start: number;
  length: number;
}

/** 解析 "长度@偏移"（偏移省略=0）；空串或非法返回 null（调用方按需抛错，
 * 口径与既有「分片 BYTERANGE 非法」一致）。 */
function parseByteRangeSpec(byteRange: string): ByteRangeSpec | null {
  if (byteRange.length === 0) {
    return null;
  }
  if (!/^\d+(@\d+)?$/.test(byteRange)) {
    return null;
  }
  const parts: string[] = byteRange.split('@');
  const length: number = Number(parts[0]);
  const start: number = parts.length > 1 ? Number(parts[1]) : 0;
  if (!Number.isSafeInteger(length) || !Number.isSafeInteger(start) ||
    length <= 0 || start < 0) {
    return null;
  }
  const spec: ByteRangeSpec = { start: start, length: length };
  return spec;
}

/** r596 Phase3：TS 伪装头剥离结果 */
interface TsStripResult {
  data: Uint8Array;
  stripped: number;
}

/** r596 Phase3：TS 伪装头剥离——部分站点在 TS 分片前拼 PNG/GIF 头字节
 * （内容伪装，不只是后缀伪装）。扫前 512B 找 188 周期同步点
 * （i、i+188、i+376 处同为 0x47，三点同命中误判概率可忽略）：
 * i=0 真 TS 零改动；找不到不裁（防误伤 fMP4/加密片，调用方另限
 * TS 路径）；找到裁掉前 i 字节。分片太短（<377B）无法验证周期，不裁。 */
function stripTsDisguiseHeader(data: Uint8Array): TsStripResult {
  if (data.byteLength < 377) {
    const keep: TsStripResult = { data: data, stripped: 0 };
    return keep;
  }
  if (data[0] === 0x47 && data[188] === 0x47 && data[376] === 0x47) {
    const keep: TsStripResult = { data: data, stripped: 0 };
    return keep;
  }
  const scanLimit: number = Math.min(512, data.byteLength - 376);
  for (let i: number = 1; i < scanLimit; i++) {
    if (data[i] === 0x47 && data[i + 188] === 0x47 && data[i + 376] === 0x47) {
      // slice 拷贝使 .buffer 与视图等长（writeSync 写 data.buffer，subarray 会连伪装头一起写）
      const cut: TsStripResult = { data: data.slice(i), stripped: i };
      return cut;
    }
  }
  const none: TsStripResult = { data: data, stripped: 0 };
  return none;
}

/** r189 M-31：TS 载荷 span（分片缓冲里的 [起始偏移, 长度]） */
interface TsSpan {
  off: number;
  len: number;
}

/** r189 M-31：TS 里的一个 PES 包（加密载荷 spans 拼起来是一段 CTR 流） */
interface TsPesPacket {
  pid: number;
  streamId: number;
  spans: TsSpan[];
  /** 本 PES 包在该 PID 里的序号（IV 递增用） */
  index: number;
}

/** r188 M-31：senc 子样本加密分段（clear 字节数 / encrypted 字节数） */
interface Fmp4Subsample {
  clear: number;
  encrypted: number;
}

/** r188 M-31：SAMPLE-AES 的一个媒体样本（fMP4 moof/trun 定位） */
interface Fmp4Sample {
  /** 样本数据在分片缓冲里的起始偏移 */
  start: number;
  /** 样本数据长度（字节） */
  length: number;
  /** 本样本的 CTR 初始向量（16 字节） */
  iv: Uint8Array;
  /** 子样本加密分段：[clear 字节数, encrypted 字节数]；空 = 整样本加密 */
  subsamples: Fmp4Subsample[];
  trackId: number;
  hasExplicitIv: boolean;
}

/** r188 M-31：fMP4 盒子（size + type + 内容区间） */
interface Fmp4Box {
  type: string;
  start: number;
  contentStart: number;
  end: number;
}

/** r188 M-31：trun 盒子解析结果 */
interface Fmp4Trun {
  hasDataOffset: boolean;
  dataOffset: number;
  sizes: number[];
}

/** r188 M-31：senc 盒子里的一个样本加密条目 */
interface Fmp4SencEntry {
  iv: Uint8Array;
  subsamples: Fmp4Subsample[];
  hasExplicitIv: boolean;
}

/** r751：init（moov）里一轨的加密参数（schm/tenc/trex 解析结果） */
interface SampleAesTrackInfo {
  trackId: number;
  scheme: string;
  cryptBlocks: number;
  skipBlocks: number;
  patternKnown: boolean;
  ivSize: number;
  constantIv: Uint8Array | null;
  isProtected: boolean;
  defaultSampleSize: number;
}

interface SampleAesInitInfo {
  tracks: SampleAesTrackInfo[];
}

interface PassiveInfoCacheEntry {
  source: HlsSegment[];
  infos: PassiveSegmentInfo[];
}

interface HostBreaker {
  times: number[];
  until: number;
  level: number;
  probing: boolean;
}

/** 分片进度（供列表页显示“分片 x/y”） */
interface SegmentProgress {
  done: number;
  total: number;
}

/** r463：Aria2 批量下载项（与 Aria2Bridge.Aria2BatchItem 同形状；桥是动态
 * import 的，不静态引类型，避免提前触发 libentry.so 加载）。 */
interface HlsAria2BatchItem {
  url: string;
  outPath: string;
  headers: Record<string, string>;
  /** "" 表示整文件，否则 "start-end" */
  range: string;
}

/** r463：Aria2 批量下载逐项结果（与 Aria2Bridge.Aria2BatchItemResult 同形状）。 */
interface HlsAria2BatchResult {
  ok: boolean;
  error: string;
  cancelled: boolean;
}

/** r514：「原生+会话头」一组的产物：拼好的请求头 + 其中 Cookie 的条数
 * （只记条数打日志，Cookie 的值不进日志、不外传）。 */
interface SessionHeaderSet {
  headers: Record<string, string>;
  cookieCount: number;
}

/** 一份解析好的播放列表：媒体分片 + fMP4 初始化分片（#EXT-X-MAP）。
 *  initUri 为空 = 传统 TS 流；非空 = fMP4 流，下载时先写初始化分片再写媒体分片。 */
interface HlsPlaylist {
  segments: HlsSegment[];
  /** 初始化分片地址（绝对），空表示 TS 流 */
  initUri: string;
  /** 初始化分片的字节区间（"长度@起点"，如 "720@0"），空表示拉整个文件 */
  initByteRange: string;
  /** r614：EXT-X-MEDIA 独立音轨清单地址（绝对），空表示无分离音轨（单流含音或无声） */
  audioUrl: string;
  /** r614：独立音轨名称（NAME/LANGUAGE 拼的展示串，仅日志） */
  audioName: string;
}

/** r614：主清单变体选择结果（地址 + 其 AUDIO 组 id，空表示变体自带音轨） */
/** 主清单一个变体的画质选项（listQualities 产出，key 为去 query 的变体地址） */
export class HlsQualityOption {
  key: string = '';
  bandwidth: number = 0;
  width: number = 0;
  height: number = 0;
  codecs: string = '';
  audioGroup: string = '';
}

interface VariantPick {
  url: string;
  audioGroup: string;
  bandwidth: number;
  height: number;
  width: number;
  codecs: string;
  /** 折算后码率：带 AUDIO 组且 codecs 含 ac-3/ec-3 时按 0.9 折（兼容性优先 AAC） */
  effectiveBandwidth: number;
}

// ---- 以下两方法插入 HlsDownloader 类内 ----

/** r154 刷新清单的结果：新清单 + 正文（调用方把正文和指纹写回任务并落库） */
interface RefreshedPlaylist {
  playlist: HlsPlaylist;
  text: string;
}

/** 下载器回调 */
interface HlsHooks {
  /** 分片进度（已下载/总数） */
  onProgress: (task: DownloadTaskInfo, done: number, total: number) => void;
  /** r473：等 aria2 会话状态（已按轮聚合：本轮只报一次 true、首次出数据报 false） */
  onSessionWait?: (task: DownloadTaskInfo, waiting: boolean) => void;
  /** r543：挂起待补状态（主体已下完、只剩挂起片等回前台补抓时 true，补齐/收尾 false） */
  onParkedWait?: (task: DownloadTaskInfo, waiting: boolean) => void;
  /** r616：独立音轨阶段进度（阶段/音轨片数已写任务运行时字段，引擎刷卡面+通知） */
  onAudioStage?: (task: DownloadTaskInfo) => void;
  /** 全部完成 */
  onComplete: (task: DownloadTaskInfo) => void;
  /** 失败（带原因） */
  onFailed: (task: DownloadTaskInfo, err: string) => void;
}

/** r473：会话等待按轮聚合状态（HlsDownloader.start 内用，见 sessionWaitCb） */
interface SessionWaitAgg {
  /** 本轮已上报过等待中 */
  shown: boolean;
  /** 已出数据封口，后续批的等待不再上报 */
  sealed: boolean;
}

/**
 * r544：一轮挂起补片的结果。filled = 本轮真补到的片数；realAttempt =
 * 本轮至少有一片真正发出了抓取（成功、或以非「未就绪」类错误失败）——
 * 全轮都是未就绪秒败（抓取根本没发出去）时为 false，等待段的安全阀
 * 不把这种轮次计入零进展（见 start 的等待补片段）。
 */
interface ParkedFillResult {
  filled: number;
  realAttempt: boolean;
}

/**
 * r535：uTLS 直拉分片失败（死亡分级用）：status>0 表示拿到了 HTTP 状态
 * （403 等——CDN 的实答，计入 3 片判死）；status=0 表示无状态传输错误
 * （证书/DNS/超时/连接类——只回落该片、不计判死）。其余失败（BYTERANGE、
 * 桥不可用、空文件）仍抛普通 Error：前两者在抛错点已直接判死本级、
 * 不经计数；空文件是本地异常，按传输错误同等对待（不计判死）。
 * r553：status 的归类在 fetchSegmentViaUtls 构造点修正——Go 侧非 2xx
 * 应答的 ERROR 行恒为「http status <code>」，只有这种才带 status；
 * body write/read 等传输 ERROR 哪怕 STATUS 行已是 200 也记 0（旧口径
 * 把 EOF 断流记成 HTTP 失败、计入判死，见构造点注）。
 */
class UtlsSegmentError extends Error {
  status: number = 0;

  constructor(message: string, status: number) {
    super(message);
    this.status = status;
  }
}

/** r532：uTLS 直拉级按任务的进度记账（每 50 片一行速率日志 + 整片完成行用） */
interface UtlsLevelProgress {
  /** 本级启动时任务已完成的分片数（续传基线：整片完成判定 = base + done） */
  base: number;
  /** 本级已直拉成功的分片数（本进程累计，跨 start 轮次不清） */
  done: number;
  /** 本级首次启动时刻（速率分母） */
  startMs: number;
  /** 任务分片总数（启动时从分片表取；取不到为 0，完成判定自动失效） */
  total: number;
  /** 「整片完成」行已打过（跨轮次累计后防重复打） */
  completedLogged: boolean;
}

/** r539：uTLS 接管配方——与 P7 探针逐项同口径的三件头（播放器实际
 * UA/Referer + P0 存量 Cookie）。fetchSegmentViaUtls 带上它时按配方
 * 发请求、不走 sessionHeadersFor 的现行口径。 */
interface UtlsRecipe {
  ua: string;
  referer: string;
  cookie: string;
}

/** r539：直拉接管的按任务状态（探针结论定路线后建，跨批次/跨 start
 * 轮次保留至接管判死或任务完成）。 */
interface TakeoverState {
  /** 'utls' = uTLS 指纹路线（P7 配方）；'native' = 原生 + P1 播放器头表 */
  route: string;
  /** native 路线的头表（P1 全量复刻，逐字用）；utls 路线为空表 */
  headers: Record<string, string>;
  /** utls 路线的配方；native 路线为 null */
  recipe: UtlsRecipe | null;
  /** 探针结论原文（触发日志判读用） */
  p1Status: number;
  p7Status: number;
  /** 接管起始分片序号（触发日志的「起」） */
  startIndex: number;
  /** 接管启动时刻（速率分母） */
  startedAt: number;
  /** 接管已成功片数（速率/完成行用） */
  done: number;
  /** 门控类（HTTP 403 实答）累计失败数（满 3 判死接管、退回旁听；
   * r553 起单片 HTTP 错误与传输错误不计，见 noteTakeoverFailure） */
  httpFails: number;
  /** 「整段接管完成」行已打过 */
  completedLogged: boolean;
  /** r562：接管单片计时记账（成功+失败都计）——2026-12-11 FC2 接管
   * 11.8 片/分、批耗时 1.2–73 秒剧烈波动，定位慢片分布用。timedSegs
   * 为已计时片数，segMsTotal/segMsMax 为总/最大单片耗时，slowSegs
   * 为 >10 秒慢片数，bytesDone 为接管成功总字节（批长字节上限估算用） */
  timedSegs: number;
  segMsTotal: number;
  segMsMax: number;
  slowSegs: number;
  bytesDone: number;
  /** r564：播放器实际取片主机（探针结论带出；空 = 未观测到） */
  playerHost: string;
  /** r564：清单首片主机（分片 URL 改写的源主机判据） */
  playlistHost: string;
  /** r564：当前是否改打播放器主机——两者皆知且不同才为 true；
   * 播放器主机路线判死（403 三振/传输连败）后翻 false 回落清单
   * 主机，接管本身不死、不退回旁听 */
  usePlayerHost: boolean;
  /** r564：播放器主机路线门控类（403）累计失败（满 3 回落清单
   * 主机；该路线任一片成功即清零，与清单路线的 httpFails 分开记，
   * 不污染接管判死与 host 标记） */
  playerHttpFails: number;
  /** r564：播放器主机路线传输错误连败计数（任一片成功/服务器实答
   * 即清零；连败满 6 判该主机不可达、回落清单主机——传输错误在
   * 清单路线不计判死，但换主机路线需要一条不可达退出路） */
  playerTransportStreak: number;
  /** r565/r588：接管自适应并发当前值（起步=配置值、下限 2、上限
   * concCap，见 TAKEOVER_CONC_* 注）——工人池以它为在途闸门，跨批保留 */
  concurrency: number;
  /** r588：接管并发配置值（SettingsStore.takeoverConcurrency，2/4/8/12
   * 默认 8）——自适应与 429/503 降级恢复的上限，建状态时快照 */
  concConfig: number;
  /** r588：当前并发上限——平时=concConfig；遇 429/503 立即降至 4，
   * 连续成功满 20 片 +2 逐步恢复至 concConfig */
  concCap: number;
  /** r588：429/503 降级后连续成功片数（恢复计数；再遇 429/503 清零） */
  rateSuccessStreak: number;
  /** r565：自适应评估窗口——自上次评估以来已结算片数与单片耗时和
   * （成功+失败都计，与 timedSegs 同口径）；满 20 片评估一次均时 */
  adaptSegs: number;
  adaptMsTotal: number;
  /** r604：同主机 5xx 熔断——10 秒窗口内 5xx（503 除外，走限速口径）
   * 失败时刻表；满 3 次熔断该主机直拉，冷却后单探针恢复 */
  hostBreakers: Map<string, HostBreaker>;
  hedgeActive: number;
  /** r604：自适应并发滞回——上次升降档时刻与方向（1 升/-1 降） */
  adaptLastChangeAt: number;
  adaptLastDir: number;
  /** r607：连接池健康度——EOF/连接复用类传输错误时刻表（60s 窗口）；
   * 满 3 次进惩罚期（有效并发再 -2、下限 2，60s），到期自动恢复。
   * EOF 不进自适应样本（r602）故旧口径无降档保护，连接池已病还满
   * 并发打只会连环 EOF+清池重试（11:06:34 五片同秒 EOF 实证） */
  eofTimes: number[];
  eofPenaltyUntil: number;
}

/**
 * r707：探针接管配方落盘记录（.hls_takeover_recipe_<taskid>.json，任务输出目录，
 * HlsDownloader 自管，与 .hls_browser_only_marks / .hls_write_truth 同口径——
 * hlsDoneSegments 的载体是 DownloadStore 任务记录、红线不动，故配方走旁路文件）。
 * 目的：探针 P7/P1 配方跨进程重启复用——2026-12-13 真机日志 15:03 应用被系统
 * 回收、15:08 重启后内存 verdict 丢失，已打标任务掉回独立 uTLS 级 403 三连败、
 * 再回落旁听重跑探针，白耗一轮；落盘后 start 直接 seed verdict、批次边界建
 * 接管状态直拉。失效回退：接管撞 403 判死即删盘（见 noteTakeoverFailure），
 * 下轮重新探针挣新配方，绝不把过期配方写死。
 */
interface PersistedTakeoverRecipe {
  taskId: string;
  /** 落盘时刻（毫秒）：仅作老化保护参考，判活靠 403 判死的失效回退 */
  savedAt: number;
  verdict: DiagTakeoverVerdict;
}

/** r563：接管单片一次尝试（原请求或对冲）的结算结果——对冲竞速用：
 * 任一成功即胜；两者皆败才按原请求错误走 noteTakeoverFailure
 * （对冲本身不计三振/判死）。ms 为自该片起跑至本路结算的耗时。 */
interface TakeoverFetchOutcome {
  ok: boolean;
  buf: ArrayBuffer | null;
  err: Error | null;
  who: string;
  ms: number;
}

/** r550：写盘真相旁路记录（.hls_write_truth_<任务id>.json，HlsDownloader
 * 自管，与 .hls_spool/.hls_browser_only_marks 同口径——hlsDoneSegments 的
 * 载体是 DownloadStore 任务记录、红线不动，故真相走旁路文件）。只由
 * writeOneBuf 在「分片序号恰等于当前写盘点」的顺序写盘成功后更新：
 * writtenSegments/writtenBytes 永远是目标文件里严格前缀的真实片数/字节，
 * 续传校验（validateResumeTruth）据此与落盘计数对账。 */
interface HlsWriteTruth {
  taskId: string;
  playlistKey: string;
  writtenSegments: number;
  writtenBytes: number;
}

const MAX_RETRY = 3;
/** 并发上限（还要跟设置里的 maxThreads 取小一点，避免和分段下载抢带宽抢太狠） */
const MAX_CONCURRENCY_HL: number = 6;
/** r533：uTLS 直拉级并发路数（用户拍板 4 路；r532 串行版真机 92.3 片/分、零失败后提速） */
const UTLS_CONCURRENCY: number = 4;
/** r562：接管期批长（滑动窗口）——旧口径批长=并发数（默认 4），批屏障
 * 结算使整批耗时=最慢一片，单片长尾（服务器间歇卡片 35–73 秒）被
 * 放大成整批停滞。接管状态在册时批长放大（r562 为 16、r563 随
 * 工人 8 路放大到 32，r565 起批长随自适应并发走）、工人游标取片
 *（完成一片立即补一片），屏障只在每批出现一次。批内缓冲内存以
 * TAKEOVER_BATCH_BYTES 为上限按已接管片均字节折算批长（大片任务自动
 * 收窄），写盘/spool/补抓语义不变（仍整批结算后按序写）。 */
const TAKEOVER_BATCH: number = 32;
const TAKEOVER_BATCH_BYTES: number = 48 * 1024 * 1024;
/** r562：接管慢片日志阈值（单片耗时超过即单独一行留痕） */
const TAKEOVER_SLOW_SEG_MS: number = 10000;
/** r563：接管池工人路数 4→8（仅接管池；独立 uTLS 级与回落浏览器链
 * 封顶仍 UTLS_CONCURRENCY=4，普通路线 concurrency()/设置项不动）。
 * 真机依据（2026-12-11 FC2 r562）：头 50 片 184 片/分、均时 735ms，
 * 约 15 秒后服务器单连接涓流限速（慢片 17/100、13–96 秒/片）——
 * 限速若按单连接算，加路数可抬聚合速率；若按 IP 聚合算则无效，
 * 速率行与慢片占比即判读证据。注意 fetcher 经 napi async work
 * 派发（libuv 线程池，池大小 ETS 侧不可调、cpp 红线不动）：池若
 * 只有 4 线程，多出的工人/对冲会在池内排队，真机速率是否翻倍
 * 即池容量的判读。批长随工人放大到 32（仍 4 倍工人，屏障频率
 * 与 r562 同比），48MB 缓冲上限不变、大片自动收窄口径不变。 */
/** r565：接管自适应并发——r563 并发 8+对冲、r564 换播放器主机后
 * FC2 仍只有约 21–27 片/分、慢片 10–42 秒，限速不认主机，疑认
 * IP+批量拉取模式（播放器单路匀速取片一直正常）。假设降并发匀速
 * 拉可能 sustained 更快；但不写死低并发（快主机如 SSNI 88 片/分
 * 不能被拖慢）：起始 4，每结算约 20 片评估单片均时——均时 >6 秒
 * 并发减半（下限 2，装播放器），均时 <2 秒 +2（上限 8），调整
 * 打一行日志。工人池开满上限个循环、以当前并发为在途闸门：降
 * 并发时在途片自然落定、不再补新片；升并发时等待工人补上。 */
/** r588：起步/上限改读 SettingsStore.takeoverConcurrency（默认 8，
 * 设置页 2/4/8/12 可调）；下限 2 与慢速减半、对冲关闭逻辑不变。
 * 429/503 降级：上限立即降至 TAKEOVER_RATE_LIMIT_CAP=4、该片指数
 * 退避重试（1s 起翻倍、封顶 30s，Retry-After 更大时从其值），
 * 重试耗尽才按原口径回落旁听（429/503 本就不计判死）；连续成功
 * 满 TAKEOVER_RATE_RECOVER_EVERY 片上限 +2 恢复至配置值。 */
const TAKEOVER_CONC_MIN: number = 2;
const TAKEOVER_RATE_LIMIT_CAP: number = 4;
const TAKEOVER_RATE_RETRY_MAX: number = 4;
const TAKEOVER_RATE_RECOVER_EVERY: number = 20;
const TAKEOVER_ADAPT_EVERY: number = 20;
const TAKEOVER_ADAPT_SLOW_AVG_MS: number = 6000;
/** r602：恢复加速——快均时门槛 2000→2500ms（+2/窗口不变）；降档改
 * 每次 -2（原减半 8→4→2，2026-12-14 真机 EOF 长尾把均时顶过 6 秒
 * 后两窗口连降到 2、恢复要多窗口爬回），且传输错误失败片（EOF 等，
 * 状态 0）不进自适应样本——它们是连接事故不是服务器限速信号，
 * Go 侧已清池重试、App 侧再重试一次，样本只看成功与实答失败。 */
const TAKEOVER_ADAPT_FAST_AVG_MS: number = 2500;
/** r604：自适应滞回——升降档最小驻留 20s；60s 内反向调整须极端
 * 均时（升 <1800ms / 降 >10000ms）才放行，防 8↔6 高频震荡 */
const TAKEOVER_ADAPT_DWELL_MS: number = 20000;
const TAKEOVER_ADAPT_REVERSE_MS: number = 60000;
const TAKEOVER_ADAPT_REVERSE_FAST_MS: number = 1800;
const TAKEOVER_ADAPT_REVERSE_SLOW_MS: number = 10000;
/** r604：同主机 5xx 熔断（520/521 源站错误等；429/503 仍走限速
 * 降级口径）——10s 窗口满 3 次熔断，冷却 30s 起指数封顶 120s，
 * 冷却期新片在闸门等待不发请求、失败片延后直拉重试（至多 2 次）
 * 不集中涌旁听；冷却后单探针，成功清账渐进恢复。不计判死不变 */
const TAKEOVER_5XX_WINDOW_MS: number = 10000;
const TAKEOVER_5XX_THRESHOLD: number = 3;
const TAKEOVER_5XX_COOLDOWN_MS: number = 30000;
const TAKEOVER_5XX_COOLDOWN_MAX_MS: number = 120000;
const TAKEOVER_5XX_RETRY_MAX: number = 2;
/** r563：慢片对冲（hedged request）——接管片在途超此时长未完成，
 * 另起一路重复请求同一片，先完成者胜、败者丢弃。每片至多对冲
 * 1 次；同时在途对冲封顶 TAKEOVER_HEDGE_MAX 路。
 * r565：对冲随并发收敛——封顶 2 路；并发 ≤2
 * （装播放器匀速拉）时关闭对冲，不另起重复请求惊动限速。
 * r707：阈值由 15 秒收紧到 12 秒——2026-12-13 真机日志慢片单片
 * 普遍 10–120 秒，15 秒才对冲等于每片白等 3 秒；并发上限不动，
 * 只把慢片对冲门提前，避免顶高总并发惊动 CDN 限速。 */
const TAKEOVER_HEDGE_AFTER_MS: number = 12000;
const TAKEOVER_HEDGE_MAX: number = 2;
/** r585：普通路线尾部竞速——剩余未完成分片数 ≤ 并发数（尾部批次）时，
 * 某片在途超此时长未完成，另起一路原生请求竞速同一片，先完成者胜、
 * 败者丢弃（不写盘、不重复计数）。每片至多竞速 1 次、同时封顶 2 路；
 * 竞速走原生直拉、不碰任何判死/打标计数，失败不计三振。 */
const TAIL_HEDGE_AFTER_MS: number = 3000;
const TAIL_HEDGE_MAX: number = 2;

/** r615：普通 HLS 滑动窗口——非门禁任务批长放大为并发的倍数作预取
 * 窗口：Aria2 单会话内 max-concurrent-downloads 封顶在途、任一片完成
 * 会话自动补发下一片（真滑动，不再整批等齐慢片才发下一批）；原生/
 * 会话头/uTLS/BYTERANGE/兜底分支改封顶工人池同口径补发。批内缓冲
 * 按已写片均字节折算不超字节上限（同接管批口径）；首批无均值时保持
 * 原批长探针。门禁/已打标/host 标记/复核/接管/慢速任务不放大，
 * 受控批次节奏原样。 */
const PLAIN_WINDOW_MULT: number = 4;
const PLAIN_WINDOW_BYTES: number = 48 * 1024 * 1024;

/** r585：一批尾部竞速的共享状态（批内有效，批结束即弃） */
interface TailHedgeState {
  active: number;
  hedged: Set<number>;
}

/** r585：尾部竞速备用路已计入进度的字节（败者扣回用） */
interface TailHedgeCounted {
  bytes: number;
  settled: boolean;
}

interface HedgeResult {
  buf: ArrayBuffer;
  isHedge: boolean;
}

interface PesState {
  pes: TsPesPacket;
  headerLeft: number;
}

interface BlockRef {
  off: number;
  len: number;
}

/**
 * r521：错误前缀——清单宿主链因「旁听会话进行中、宿主被占用」让行。
 * 这不是下载失败、是等待：DownloadEngine.runTaskWithRecovery 只认这个
 * 前缀，按「不落 FAILED、不耗 failCount、退避延后重跑」处理（与真后台的
 * WEBVIEW_UNAVAILABLE 暂停口径严格分开）。r520 真机实证过旧口径的害处：
 * 让行被混在「未取到正文」的普通失败里，等待方的自动重试被连烧 1/3、2/3，
 * 会话还没结束任务先死了。
 */
export const ERR_HOST_BUSY: string = 'HOST_BUSY';

export class HlsDownloader {
  private static instance: HlsDownloader | null = null;
  private cancelFlags: Set<string> = new Set<string>();
  private pauseFlags: Set<string> = new Set<string>();
  // r456：每个任务当前运行代次的 Aria2 取消键（任务id → “任务id#代次”）。
  // start() 每开一轮换新键：暂停/取消按当前键调 native 取消，只断这一代次的
  // 在途分片；续传是新代次、新键，旧代次的取消不会误伤。条目不主动删——
  // 键带代次全局唯一，残留条目指向的键永远不会再有下载登记，是惰性的；
  // 无运行在跑时按它取消也只是 native 侧空操作。
  private runKeys: Map<string, string> = new Map<string, string>();
  private runCounter: number = 0;
  /** r635：在途 Aria2 调用计数（取消键 → 在途数；批量一会话记 1、
   * 单片逐个记）。切网打断只打真正在途的键，不打历史残留键。 */
  private aria2InFlightKeys: Map<string, number> = new Map<string, number>();
  /** r635：被切网打断的运行代次键集。native 取消回来的错误与暂停
   * 取消同形（ARIA2_CANCELLED），靠此集在结算层区分：切网打断不是
   * 停止，失败片改走兜底链在新网络立即重发；暂停/取消标志在场时
   * 仍按停止处理（用户动作优先）。新一轮 start 换键时清旧键。 */
  private netSwitchInterruptedKeys: Set<string> = new Set<string>();
  private keyCache: Map<string, Uint8Array> = new Map<string, Uint8Array>();
  private keyInFlight: Map<string, Promise<Uint8Array>> = new Map<string, Promise<Uint8Array>>();
  private passiveSegmentInfoCache: Map<string, PassiveInfoCacheEntry> =
    new Map<string, PassiveInfoCacheEntry>();
  private plainRouteProvenTasks: Set<string> = new Set<string>();
  private restoredRecipeMarks: Map<string, PersistedTakeoverRecipe> =
    new Map<string, PersistedTakeoverRecipe>();
  private sampleAesInitCache: Map<string, SampleAesInitInfo | null> =
    new Map<string, SampleAesInitInfo | null>();
  private sampleAesInitByTask: Map<string, string> = new Map<string, string>();
  private static fetchTmpSeq: number = 0;
  private segmentProgress: Map<string, SegmentProgress> = new Map();
  /** r542：每任务已「到手」（任一供片路径拉取成功、未必已写盘）的分片下标
   * 集——只服务 segmentProgress 的显示回写（见 noteDisplaySegment），与
   * 落盘口径（hlsDoneSegments）无关；start() 时以续传已写数播种，任务
   * 收尾/失败时随 segmentProgress 一并清 */
  private displayArrived: Map<string, Set<number>> = new Map();
  /** r554：每任务每片正文的来源路线标签（供片叶子函数到手时经
   * noteSegBodySource 记）——服务 writeOneBuf 解密失败时的定责日志：
   * 坏正文出自哪条供片路，凭失败行即可坐实，不再靠多任务交织的日志
   * 反推。纯内存、任务收尾随 clearParkedStateById 清。
   * r555 起兼作「普通路线出活」的证据账：打标否决、落盘标复核评估
   * 与待重验 host 标证伪都读它（见 plainRouteProven）。 */
  private segBodySource: Map<string, Map<number, string>> = new Map();
  /** r554：每任务每片的解密失败累计（本轮内）——同片累计 3 次仍解密
   * 失败才升级为任务失败（见 writeOneBuf 的 r554 注）：单片坏正文只
   * 降级重拉；密钥整体错误时第一片就会连炸到上限、以解密错误原文及
   * 时终结，不把整表轮一遍。每轮 start 入口清零（自动重试/手动续传
   * 都是新一轮、重新给预算） */
  private decryptFailCounts: Map<string, Map<number, number>> = new Map();
  // r247：Aria2 桥接模块缓存（动态 import，.so 缺失/加载失败时为 null，不抛错）。
  private static aria2Bridge: typeof import('./Aria2Bridge') | null | undefined = undefined;

  /** r247：懒加载 Aria2 桥接（动态 import；失败返回 null，调用方落回原有路径）。 */
  private static async getAria2(): Promise<typeof import('./Aria2Bridge') | null> {
    if (HlsDownloader.aria2Bridge !== undefined) {
      return HlsDownloader.aria2Bridge;
    }
    try {
      HlsDownloader.aria2Bridge = await import('./Aria2Bridge');
    } catch (e) {
      logWarn(`Aria2 桥接加载失败，HLS 全程走原有路径: ${(e as Error).message}`);
      HlsDownloader.aria2Bridge = null;
    }
    return HlsDownloader.aria2Bridge;
  }

  // r532：uTLS 桥接模块缓存（与 aria2Bridge 同口径：动态 import，
  // .so 缺失/加载失败时为 null，不抛错）。
  private static utlsBridge: typeof import('./UtlsProbeBridge') | null | undefined = undefined;

  /** r532：懒加载 uTLS 桥接（动态 import；失败返回 null，uTLS 直拉级据此
   * 按一片失败走完放弃口径，不拖垮浏览器链）。 */
  private static async getUtls(): Promise<typeof import('./UtlsProbeBridge') | null> {
    if (HlsDownloader.utlsBridge !== undefined) {
      return HlsDownloader.utlsBridge;
    }
    try {
      HlsDownloader.utlsBridge = await import('./UtlsProbeBridge');
    } catch (e) {
      logWarn(`uTLS 直拉：桥接加载失败，本级不可用: ${(e as Error).message}`);
      HlsDownloader.utlsBridge = null;
    }
    return HlsDownloader.utlsBridge;
  }

  static getInstance(): HlsDownloader {
    if (!HlsDownloader.instance) {
      HlsDownloader.instance = new HlsDownloader();
    }
    return HlsDownloader.instance;
  }

  cancel(taskId: string): void {
    this.cancelFlags.add(taskId);
    // r456：与 pause 同口径，立刻掐断在途 Aria2 分片——删任务/取消时别让
    // worker 还把整批下完（写进已 unlink 的 fd 纯耗流量，见引擎 deleteTask 注）。
    this.cancelAria2Run(taskId);
    // r543：取消/删除即清挂起与暂存（暂存文件一并删）；暂停走 pause()
    // 不经这里，挂起/暂存保留给续传轮接管
    this.clearParkedStateById(taskId);
    // r589：取消/删除清 BYTERANGE 熔断记录防泄漏（暂停保留给续传）
    this.byteRangeAria2DeadTasks.delete(taskId);
  }

  /** 暂停（r456 起不止批次边界：同时调 native 取消，在途 Aria2 分片 ≲1 秒内
   * 被摘除、本批立即结算，worker 随即走暂停对账退出——不等用户点继续） */
  pause(taskId: string): void {
    this.pauseFlags.add(taskId);
    this.cancelAria2Run(taskId);
  }

  /**
   * r456：按任务当前运行代次的取消键调 Aria2 桥的 native 取消（fire-and-forget）。
   * 桥模块在任务运行期间必然已加载（分片正经它下），getAria2 走缓存、微任务内
   * 就能发出；没有键（任务没在跑）或桥不可用时静默跳过——pauseFlags 仍会在
   * 分片边界兜底停下，只是回到旧节奏。
   */
  private cancelAria2Run(taskId: string): void {
    const key: string | undefined = this.runKeys.get(taskId);
    if (!key) {
      return;
    }
    HlsDownloader.getAria2().then((bridge: typeof import('./Aria2Bridge') | null): void => {
      if (bridge) {
        bridge.cancelDownload(key);
      }
    }).catch((): void => {
      // 桥加载失败也不影响暂停标志兜底
    });
  }

  /** r635：登记一次在途 Aria2 调用（切网打断的命中面）。 */
  private aria2InFlightEnter(key: string): void {
    if (key.length === 0) {
      return;
    }
    this.aria2InFlightKeys.set(key, (this.aria2InFlightKeys.get(key) ?? 0) + 1);
  }

  private aria2InFlightLeave(key: string): void {
    const n: number = (this.aria2InFlightKeys.get(key) ?? 0) - 1;
    if (n <= 0) {
      this.aria2InFlightKeys.delete(key);
    } else {
      this.aria2InFlightKeys.set(key, n);
    }
  }

  /** r635：切网瞬间打断在途 Aria2 分片批次/单片——旧网卡上的连接
   * 死等到超时才回（2026-12-15 日志切网后批结算仍拖 60~100 秒）。
   * 先记切网代次再发 native 取消，结算层据此把取消片改走兜底链
   * 在新网络重发，不当暂停收尾。返回打断的代次数。 */
  interruptAria2ForNetworkSwitch(): number {
    const keys: string[] = Array.from(this.aria2InFlightKeys.keys());
    if (keys.length === 0) {
      return 0;
    }
    for (const key of keys) {
      this.netSwitchInterruptedKeys.add(key);
    }
    HlsDownloader.getAria2().then((bridge: typeof import('./Aria2Bridge') | null): void => {
      if (bridge) {
        for (const key of keys) {
          bridge.cancelDownload(key);
        }
      }
    }).catch((): void => {
      // 桥不可用时在途调用按自身超时收尾，快超时已把上限压到秒级
    });
    logInfo(`切网重连：已打断 ${keys.length} 个在途 Aria2 分片批次，改走兜底链在新网络重发`);
    return keys.length;
  }

  /** r635：本任务当前代次是否被切网打断（且用户未暂停/取消）。 */
  private netSwitchInterrupted(taskId: string): boolean {
    if (this.pauseFlags.has(taskId) || this.cancelFlags.has(taskId)) {
      return false;
    }
    const key: string | undefined = this.runKeys.get(taskId);
    return key !== undefined && this.netSwitchInterruptedKeys.has(key);
  }

  /** r456：这个错误是不是 Aria2 被取消（native 原因串带 ARIA2_CANCELLED 标记）。
   * 取消不是失败：分片层不许拿它走兜底/重试链（否则暂停会被重试越拖越久）。 */
  private static isAria2Cancelled(e: Object | string): boolean {
    return HlsDownloader.errorText(e).indexOf('ARIA2_CANCELLED') >= 0;
  }

  getSegmentProgress(taskId: string): SegmentProgress | undefined {
    return this.segmentProgress.get(taskId);
  }

  /** r542：分片「到手」显示回写（统一回写点）——卡片「分片 N/总数」读
   * segmentProgress，该表原本只在 start() 写盘循环逐片更新：整批要等全批
   * 结算+写盘才动，旁听慢批单批可达数十秒、期间字节在涨而分片恒停开局
   * 值（真机实证 0/1972）；r540 只在一个分支的结算点前推、其余供片路径
   * （sessionNative / Aria2 批量 / 接管池逐片到手）全不经过，仍旧恒 0。
   * 改统一口径：任一供片路径每拉到一片即经本方法回写——按任务记已到手
   * 下标集，显示值 = 集合大小、只增不减。纯显示供数：落盘
   * hlsDoneSegments、写盘循环的 done 本值、续传口径一概不碰；写盘侧 set
   * 时取两者较大值防显示回退（见写盘循环注） */
  private noteDisplaySegment(task: DownloadTaskInfo, segIndex: number): void {
    let arrived: Set<number> | undefined = this.displayArrived.get(task.id);
    if (!arrived) {
      arrived = new Set<number>();
      this.displayArrived.set(task.id, arrived);
    }
    if (arrived.has(segIndex)) {
      return;
    }
    arrived.add(segIndex);
    const prog: SegmentProgress | undefined = this.segmentProgress.get(task.id);
    if (prog && arrived.size > prog.done) {
      this.segmentProgress.set(task.id, { done: arrived.size, total: prog.total });
    }
  }

  /** r554：记一片正文的来源路线（各供片叶子函数到手时调，与
   * noteDisplaySegment 同点位风格）。后到覆盖先到——补抓重拉回来的片
   * 以补抓路线为准（writeOneBuf 解密的正是那一份正文）。r555 起兼作
   * 普通路线出活的证据账（见 segBodySource 声明处注）。 */
  private noteSegBodySource(task: DownloadTaskInfo, segIndex: number, label: string): void {
    let m: Map<number, string> | undefined = this.segBodySource.get(task.id);
    if (!m) {
      m = new Map<number, string>();
      this.segBodySource.set(task.id, m);
    }
    m.set(segIndex, label);
    // r555：待重验 host 标的证伪钩子——普通路线在该分片 host 实际出
    // 活，即「该 host 只认浏览器门」不成立，待重验标当场删除（已确
    // 认标不在此动，见 BrowserGateHosts.dropPending 注）。热路径上
    // 只多一次标签判 + 一次 Map 查，命中才落盘。
    if (HlsDownloader.isPlainRouteSource(label)) {
      this.plainRouteProvenTasks.add(task.id);
      const segs: HlsSegment[] | undefined = this.playlistSegments.get(task.id);
      const seg: HlsSegment | undefined = segs ? segs[segIndex] : undefined;
      if (seg && seg.index === segIndex && BrowserGateHosts.isUrlPending(seg.uri)) {
        BrowserGateHosts.dropPendingByUrl(seg.uri);
      }
    }
  }

  /** r555：「普通路线」来源标签判据——不依赖浏览器会话/指纹的经典
   * 链各级（Aria2 单片/批量、原生、原生+会话头）。判定「该站不是
   * 系统性浏览器门」的唯一证据形态：这些路线在本任务里实际出过活。 */
  private static isPlainRouteSource(label: string): boolean {
    return label === 'Aria2' || label === 'Aria2 批量' ||
      label === '原生' || label === '原生+会话头' ||
      label === '原生Range(BYTERANGE)' || label === '尾部竞速原生';
  }

  /**
   * r555：本任务（本进程内）是否已有分片经普通路线到手——是则该站
   * 不是 jd60 式系统性指纹门（那种门下普通路线全程零出活），个别片
   * 的双 403 只能是令牌/会话类边缘失败。服务两个判读点：打标否决
   * （markBrowserOnlyTask）与落盘标复核评估（fetchBatchSettled）。
   */
  private plainRouteProven(taskId: string): boolean {
    if (this.plainRouteProvenTasks.has(taskId)) {
      return true;
    }
    const m: Map<number, string> | undefined = this.segBodySource.get(taskId);
    if (!m) {
      return false;
    }
    let proven: boolean = false;
    m.forEach((label: string): void => {
      if (HlsDownloader.isPlainRouteSource(label)) {
        proven = true;
      }
    });
    return proven;
  }

  /**
   * r558：终局失败一行结构化归因——只读汇总本轮状态拼一行，引擎
   * onTaskFailed 写 errorMessage 时拼接、日志同步打一行。不改任何
   * 下载判定/调度，纯汇总展示。字段以现有状态可得性为准、拿不到
   * 就省略不编造：探针没跑过不写探针段；普通路线一条供片记录都
   * 没有（清单都没解析到）时写「无记录」而非「未出活」，防误导。
   * 本轮口径：自动重试每轮覆盖 errorMessage，终局那行才是定版。
   * 失败出口不清挂起/来源账/解密计数（只完成/取消/删除清），故
   * onTaskFailed 时刻本轮状态仍在册。
   */
  failureAttribution(task: DownloadTaskInfo, error: string): string {
    const parts: string[] = [];
    const host: string = BrowserGateHosts.hostOf(task.url);
    if (host.length > 0) {
      parts.push(`host=${host}`);
    }
    if (task.hlsTotalSegments > 0) {
      parts.push(`分片=${task.hlsDoneSegments}/${task.hlsTotalSegments}`);
    } else if (task.hlsDoneSegments > 0) {
      parts.push(`分片=已写${task.hlsDoneSegments}`);
    }
    parts.push(`挂起=${this.parkedSegs.get(task.id)?.size ?? 0}`);
    const srcMap: Map<number, string> | undefined = this.segBodySource.get(task.id);
    if (!srcMap || srcMap.size === 0) {
      parts.push('普通路线=无记录');
    } else {
      parts.push(`普通路线=${this.plainRouteProven(task.id) ? '出活' : '未出活'}`);
    }
    const dead: string[] = [];
    if (this.takeoverDeadTasks.has(task.id)) {
      dead.push('接管');
    }
    if (this.passiveDeadTasks.has(task.id)) {
      dead.push('旁听软');
    }
    if (this.passiveHardDeadTasks.has(task.id)) {
      dead.push('旁听硬');
    }
    if (this.utlsDeadTasks.has(task.id)) {
      dead.push('uTLS独立');
    }
    parts.push(`判死=${dead.length > 0 ? dead.join('/') : '无'}`);
    const verdict: DiagTakeoverVerdict | null = CdpPassiveSniffer.takeoverVerdict(task.id);
    if (verdict) {
      parts.push(`探针=P1:${verdict.p1Status} P7:${verdict.p7Status}`);
    }
    let decryptFails: number = 0;
    const cntMap: Map<number, number> | undefined = this.decryptFailCounts.get(task.id);
    if (cntMap) {
      cntMap.forEach((n: number): void => {
        decryptFails += n;
      });
    }
    parts.push(`解密失败=${decryptFails}`);
    parts.push(`错误=${HlsDownloader.attributionErrorText(error)}`);
    return `归因：${parts.join(' ')}`;
  }

  /** r558：归因行里的错误原文压成单行并限长（一行可读、不撑爆列表卡） */
  private static attributionErrorText(error: string): string {
    const flat: string = error.replace(/\s+/g, ' ').trim();
    return flat.length > 240 ? `${flat.substring(0, 240)}…` : flat;
  }

  /** 每个任务开始前清理标志（之前暂停/取消过的任务重跑时必须复位） */
  private resetFlags(taskId: string): void {
    this.cancelFlags.delete(taskId);
    this.pauseFlags.delete(taskId);
  }

  /**
   * r543：这个错误是不是「浏览器组件不可用」类——分片本身没问题、只是
   * 浏览器在后台被系统分离，无路可走，应挂起待补而不是判任务失败。
   * 认入清单（按现行错误串口径，逐条与产地对过）：
   * 1) WEBVIEW_UNAVAILABLE 前缀（真后台分离，HttpClient.
   *    makeWebViewUnavailableError 的后台变体）；
   * 2) WEBVIEW_DETACHED 前缀（前台但浏览器页已销毁的分离变体）；
   * 3) ArkWeb 原始 Init error 串「must be associated with a Web
   *    component」（未被包装成上面两种标记时，与 HttpClient.
   *    isWebViewUnavailableError 的第三条判据同口径）；
   * 4) 「旁听等待：应用在后台」开头（旁听级自己的后台信号：应用在
   *    后台、宿主 Web 已分离）；
   * 5) 仅当判定时刻应用确实不在前台时：「WebView 未就绪」「宿主 Web
   *    未挂载」「宿主 Web 已分离」类未就绪串（后台时它们就是分离症状；
   *    前台时可能是启动竞态的瞬时未就绪，不归挂起、走现行口径）。
   * 403、传输错误、判死类错误一概不认——它们仍走现行各级口径。
   */
  private static isParkClassError(err: Error): boolean {
    const msg: string = err.message;
    if (msg.startsWith(ERR_WEBVIEW_UNAVAILABLE) || msg.startsWith(ERR_WEBVIEW_DETACHED)) {
      return true;
    }
    if (msg.indexOf('must be associated with a Web component') >= 0) {
      return true;
    }
    if (msg.startsWith('旁听等待：应用在后台')) {
      return true;
    }
    if (!WebViewFetcher.isAppForeground() &&
      (msg.indexOf('WebView 未就绪') >= 0 || msg.indexOf('宿主 Web 未挂载') >= 0 ||
        msg.indexOf('宿主 Web 已分离') >= 0)) {
      return true;
    }
    return false;
  }

  /**
   * r553：浏览器页兜底各级的进链预检——WebView 下载 / 浏览器页 CDP /
   * WebView fetch 三级全绑浏览器页组件：应用在后台（组件被系统分离）
   * 或浏览器页根本没打开（导航栈无此页）时，三级注定全灭。旧行为是
   * 每片逐级空撞（2026-12-10 11:22:04 与 12:06:08 实证：每片约 30
   * 毫秒连撞四级、单秒刷 16 行警告；前台没开浏览器页时还要先白等
   * 12 秒挂载等待）。进链前只判两个同步事实：
   * - 应用不在前台 → 回后台变体不可用错误（WEBVIEW_UNAVAILABLE）；
   * - 前台但浏览器页不在导航栈（isBrowserPagePresent，r523 同步
   *   事实）→ 回前台变体（WEBVIEW_DETACHED）。
   * 两者都是各级全灭时本来就会产出的同形错误——上层（挂起转换 /
   * 引擎暂停口径）对待与逐级撞完逐字一致，只是免去空撞与等待。
   * 误判保护：预检判死只走挂起/暂停路径、分片不丢——回前台或打开
   * 浏览器页后，挂起片由宿主补片链补抓、后续批次预检自然放行；
   * 前台且页在场时预检恒放行，其后的 waitUntilReady 挂载竞态等待
   * 与各级口径一律不动。
   */
  private browserPageBlocker(): Error | null {
    if (!WebViewFetcher.isAppForeground()) {
      return makeWebViewUnavailableError(false);
    }
    if (!WebViewFetcher.isBrowserPagePresent()) {
      return makeWebViewUnavailableError(true);
    }
    return null;
  }

  /**
   * r544：「未就绪」类瞬时失败——抓取根本没发出去（组件未挂载/未就绪/
   * 已分离、旁听会话没建起来），不代表这条路走不通。挂起补片的安全阀
   * 据此区分轮次：全轮未就绪秒败不计零进展（r543 的阀按轮计数、秒败
   * 也耗阀值，前台停在非浏览器页时会把任务误停——2026-12-10 08:53
   * 真机实证）。与 isParkClassError 的区别：那个判「该不该挂起」（还看
   * 前后台），这个只判「抓取有没有真正发出」，不看前后台。
   */
  private static isNotReadyError(err: Error): boolean {
    const msg: string = err.message;
    if (msg.startsWith(ERR_WEBVIEW_UNAVAILABLE) || msg.startsWith(ERR_WEBVIEW_DETACHED)) {
      return true;
    }
    if (msg.startsWith('旁听等待')) {
      return true;
    }
    return msg.indexOf('WebView 未就绪') >= 0 ||
      msg.indexOf('宿主 Web 未挂载') >= 0 ||
      msg.indexOf('宿主 Web 已分离') >= 0 ||
      msg.indexOf('宿主页面不可用') >= 0 ||
      msg.indexOf('must be associated with a Web component') >= 0;
  }

  /**
   * r549：本地文件类内部错误——分片正文文件在本地缺失，抓取请求根本
   * 没发出去，与 r544「未就绪」同类。来源有二：fs 原始错误文案
   * （Stat failed / No such file or directory），与旁听级自愈后抛的
   * 专用标记（旁听正文未落盘）。补片轮次因此失败不算真尝试、不烧
   * 尾段安全阀（2026-12-10 尾段补片 1690 五轮被内部文件错误烧穿阀
   * 门、任务被误判 FAILED 实证）。
   */
  private static isLocalFileError(err: Error): boolean {
    const msg: string = err.message;
    return msg.indexOf('Stat failed') >= 0 ||
      msg.indexOf('No such file or directory') >= 0 ||
      msg.indexOf('旁听正文未落盘') >= 0;
  }

  /**
   * r543：任务此刻有没有「不依赖浏览器」的活路——挂起放行的第一臂
   * （挂起的前提是任务主体还能靠网络路径继续推进）；
   * r552 起 convertParkedErrors 另有第二臂：已打标/host 标记任务凭
   * 宿主路线同许挂起，不再只看本函数：
   * - 直拉接管进行中（takeoverStates 在册）；
   * - 主路本就是网络路径的任务（非 browserOnly / 非 hostGate：Aria2 /
   *   原生 / 原生+会话头，浏览器只是兜底尾巴）；
   * - 已打标任务但独立 uTLS 级还没判死（网络级仍在跑）。
   * 都不沾的（未接管的纯旁听任务、uTLS 已判死且无接管的已打标任务）
   * 是整条路都依赖浏览器的任务——不挂起，后台分离时维持现行
   * 「引擎按 WEBVIEW_UNAVAILABLE 暂停、回前台自动续传」口径不变。
   */
  private taskHasNetworkRoute(taskId: string): boolean {
    if (this.takeoverStates.has(taskId)) {
      return true;
    }
    if (!this.browserOnlyTasks.has(taskId) && !this.hostGateTasks.has(taskId)) {
      return true;
    }
    if (this.browserOnlyTasks.has(taskId) && !this.utlsDeadTasks.has(taskId)) {
      return true;
    }
    return false;
  }

  /** r543：挂起待补状态上报（经 start 登记的回调到引擎，引擎侧去重） */
  private setParkedWait(task: DownloadTaskInfo, waiting: boolean): void {
    const cb: ((waiting: boolean) => void) | undefined = this.parkedCallbacks.get(task.id);
    if (cb) {
      cb(waiting);
    }
  }

  /**
   * r543：把一片记入挂起集。日志只打每轮挂起的第一片（片号 + 原因），
   * 后续同轮挂起不再逐片刷屏，总数由补片/等待段的日志交代。判定时刻
   * 在后台时顺手落下短路闩（见 parkLatchTasks 注）。
   */
  private parkSegment(task: DownloadTaskInfo, seg: HlsSegment, err: Error): void {
    let set: Set<number> | undefined = this.parkedSegs.get(task.id);
    if (!set) {
      set = new Set<number>();
      this.parkedSegs.set(task.id, set);
    }
    const isFirst: boolean = set.size === 0;
    set.add(seg.index);
    this.parkedErrors.set(task.id, err);
    if (!WebViewFetcher.isAppForeground()) {
      this.parkLatchTasks.add(task.id);
    }
    if (isFirst) {
      logInfo(`分片挂起：分片 ${seg.index} 因浏览器组件不可用挂起待补（${err.message}），任务 ${task.id} 其余分片走网络路径继续`);
    }
  }

  /**
   * r605：查池收口——某片是否已有现成副本（暂存文件或旁听抄取池），
   * 有则读走并回缓冲（暂存登记/池文件一并清），无则回 null。状态机
   * 原子性补丁：分片的「到手」事实散在三处（批次 settledBufs、暂存
   * 集 spoolSegs、旁听 covered 池），而挂起判定只看批次结算错误——
   * 兜底工人先以 WEBVIEW_DETACHED 结算、旁听扫掠随后抄到的片会被
   * 误挂起、再被补片泵 4~5ms 秒补空转（2026-12-14 10:51:38 分片
   * 588/590 实证，588 字节与 10:51:19 已抄结果逐字一致）。转挂起前
   * 与补片真抓前先过本函数，命中即按已到手结算。字节计数口径：
   * 暂存副本在落暂存时已计过 downloadedSize，不再加；旁听池副本从未
   * 计数（正常消费路径 fetchSegmentViaPassiveSniff 读走时才加），
   * 这里读走时补加并回调 onBytes（传了才加，防无回调处双算/漏算
   * 口径漂移——convertParkedErrors 的调用方都持有 onBytes）。
   */
  private consumePooledSegment(task: DownloadTaskInfo, seg: HlsSegment,
    onBytes?: (task: DownloadTaskInfo) => void): ArrayBuffer | null {
    const spoolMap: Map<number, string> | undefined = this.spoolSegs.get(task.id);
    const spoolPath: string | undefined = spoolMap?.get(seg.index);
    if (spoolMap && spoolPath !== undefined) {
      try {
        const buf: ArrayBuffer = HlsDownloader.readSpoolBuf(spoolPath);
        spoolMap.delete(seg.index);
        if (spoolMap.size === 0) {
          this.spoolSegs.delete(task.id);
        }
        try {
          fs.unlinkSync(spoolPath);
        } catch (e) {
          // 暂存文件删不掉不阻塞
        }
        logInfo(`分片 ${seg.index} 已在暂存池（${buf.byteLength} 字节），直接收口不挂起/不重抓`);
        return buf;
      } catch (e) {
        // 暂存文件读不出（被清/损坏）：摘登记落到旁听池再查，查不到照常挂起
        spoolMap.delete(seg.index);
        logWarn(`分片 ${seg.index} 暂存副本读取失败（${HttpClient.normalizeError(e as Object).message}），继续查旁听池`);
      }
    }
    const sniffPath: string = CdpPassiveSniffer.peekCopiedPath(task.id, seg.index);
    if (sniffPath.length > 0) {
      try {
        const buf: ArrayBuffer = HlsDownloader.readSpoolBuf(sniffPath);
        try {
          fs.unlinkSync(sniffPath);
        } catch (e) {
          // 池文件删不掉不阻塞（会话收尾会清）
        }
        if (onBytes) {
          task.downloadedSize += buf.byteLength;
          onBytes(task);
        }
        this.noteSegBodySource(task, seg.index, '旁听抄片');
        logInfo(`分片 ${seg.index} 已在旁听池（${buf.byteLength} 字节），直接收口不挂起/不重抓`);
        return buf;
      } catch (e) {
        logWarn(`分片 ${seg.index} 旁听池副本读取失败（${HttpClient.normalizeError(e as Object).message}），照常挂起待补`);
      }
    }
    return null;
  }

  /**
   * r543：批次结算后的挂起转换——本批结算错误里凡属「浏览器组件不可
   * 用」类的，从失败改记挂起（清错误、记批内下标给 start 定位缺口、
   * 入挂起集）。在 fetchBatchSettled 各分支收尾处调用，覆盖接管回落 /
   * 独立 uTLS 回落 / 会话原生兜底 / Aria2 兜底尾巴里落进浏览器链的全
   * 部结算结果；接管池与 uTLS 级自身的传输错误不经这里（它们先进待
   * 回落清单、由浏览器链的结果定性）。
   * r552：放行口径见函数内注——网络活路之外，已打标/host 标记任务
   * （有宿主路线可走）同许挂起，前台后台变体同等待遇。
   */
  private convertParkedErrors(task: DownloadTaskInfo, batch: HlsSegment[],
    settledBufs: (ArrayBuffer | null)[], settledErrs: (Error | null)[],
    onBytes?: (task: DownloadTaskInfo) => void): void {
    // r552：放行条件扩一臂——已打标/host 标记任务（带嗅探清单正文与
    // 来源页、宿主补片链就是它们的活路）同样许挂起，不再被「此刻有
    // 没有网络活路」卡住。旧门只认 taskHasNetworkRoute：接管一判死、
    // 状态对象删除，host 任务三臂全落空 → 主链里的 WEBVIEW_DETACHED
    // （前台变体）无人转挂起、逐级传播成任务失败并烧自动重试
    // （2026-12-10 11:41 实证，与后台变体 WEBVIEW_UNAVAILABLE 在
    // 11:40 被挂起/暂停形成对照——同类错误两种待遇正是病根）。挂起
    // 后任务走既有暂存/等待补片段：回前台由宿主链补抓、补齐冲刷收
    // 尾；纯浏览器任务在后台不再经引擎 WEBVIEW_UNAVAILABLE 暂停、
    // 改在等待补片段里低频轮询前台信号（暂停/取消标志照常接住）。
    if (!this.taskHasNetworkRoute(task.id) &&
      !this.browserOnlyTasks.has(task.id) && !this.hostGateTasks.has(task.id)) {
      return;
    }
    for (let idx: number = 0; idx < batch.length; idx++) {
      const err: Error | null = settledErrs[idx];
      if (err && settledBufs[idx] === null && HlsDownloader.isParkClassError(err)) {
        // r605：转挂起前先查池——旁听扫掠/迟到收口可能已把本片抄进
        // 池/暂存，结算错误只是兜底工人先落的旧账。命中按已到手结算，
        // 不进挂起集、补片泵不必再秒补空转（见 consumePooledSegment）。
        const pooled: ArrayBuffer | null =
          this.consumePooledSegment(task, batch[idx], onBytes);
        if (pooled !== null) {
          settledBufs[idx] = pooled;
          settledErrs[idx] = null;
          this.noteDisplaySegment(task, batch[idx].index);
          continue;
        }
        settledErrs[idx] = null;
        let bp: Set<number> | undefined = this.batchParked.get(task.id);
        if (!bp) {
          bp = new Set<number>();
          this.batchParked.set(task.id, bp);
        }
        bp.add(idx);
        this.parkSegment(task, batch[idx], err);
      }
    }
  }

  /** r543：暂存文件路径（任务输出目录，与 Aria2 批量临时文件同口径） */
  private static spoolPathOf(task: DownloadTaskInfo, segIndex: number): string {
    // r631：暂存片进 video/<taskId> 临时子目录，不再与成品同目录平铺
    return `${TempDirs.taskTempDir(task)}/.hls_spool_${task.id}_${segIndex}.tmp`;
  }

  /** r631：读既有暂存片时新位置优先、历史平铺位置兜底（升级前暂停的任务续传不丢片） */
  private static spoolPathExisting(task: DownloadTaskInfo, segIndex: number): string {
    const fresh: string = HlsDownloader.spoolPathOf(task, segIndex);
    try {
      if (fs.accessSync(fresh)) {
        return fresh;
      }
    } catch (e) {
      // 查不到走历史位置
    }
    return `${TempDirs.legacyDirOf(task)}/.hls_spool_${task.id}_${segIndex}.tmp`;
  }

  /**
   * r543：把已拉到的一片落暂存文件并登记。写失败（磁盘满等）是真失败、
   * 照常抛给 start 的失败口径，不吞。
   */
  private spoolBuf(task: DownloadTaskInfo, seg: HlsSegment, buf: ArrayBuffer): void {
    const path: string = HlsDownloader.spoolPathOf(task, seg.index);
    const f: fs.File = fs.openSync(path,
      fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
    try {
      writeFully(f.fd, buf);
    } catch (e) {
      try {
        fs.closeSync(f);
      } catch (e2) {
        // 关失败不掩盖写失败
      }
      try {
        fs.unlinkSync(path);
      } catch (e2) {
        // 残片删不掉不掩盖写失败
      }
      throw e as Error;
    }
    fs.closeSync(f);
    let m: Map<number, string> | undefined = this.spoolSegs.get(task.id);
    if (!m) {
      m = new Map<number, string>();
      this.spoolSegs.set(task.id, m);
    }
    m.set(seg.index, path);
  }

  /** r543：读回一片暂存文件（读完由调用方删文件，与旁听抄片读法同口径） */
  private static readSpoolBuf(path: string): ArrayBuffer {
    const stat: fs.Stat = fs.statSync(path);
    if (stat.size <= 0) {
      throw new Error('暂存分片是空文件');
    }
    const f: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY);
    try {
      const buf: ArrayBuffer = new ArrayBuffer(stat.size);
      readFullyExact(f.fd, buf);
      return buf;
    } finally {
      fs.closeSync(f);
    }
  }

  /** r543：清一个任务的挂起/暂存状态（暂存文件一并删，删不掉不阻塞） */
  private clearParkedStateById(taskId: string): void {
    const spoolMap: Map<number, string> | undefined = this.spoolSegs.get(taskId);
    if (spoolMap) {
      spoolMap.forEach((path: string): void => {
        try {
          fs.unlinkSync(path);
        } catch (e) {
          // 暂存文件删不掉不阻塞
        }
      });
      this.spoolSegs.delete(taskId);
    }
    this.parkedSegs.delete(taskId);
    this.parkedErrors.delete(taskId);
    this.batchParked.delete(taskId);
    this.parkLatchTasks.delete(taskId);
    // r554：定责/解密计数两表随挂起状态一并清（任务完成/删除点位）
    this.segBodySource.delete(taskId);
    this.plainRouteProvenTasks.delete(taskId);
    this.decryptFailCounts.delete(taskId);
  }

  /** r543：任务删除时由引擎调用（与 clearPersistedBrowserOnlyMark 同点位） */
  clearParkedState(task: DownloadTaskInfo): void {
    this.clearParkedStateById(task.id);
    // r550：任务删除时写盘真相一并清（防陈旧真相被同名文件误读；
    // 任务 id 带时间戳+随机后缀、不会复用，这里只是卫生）
    this.deleteWriteTruth(task);
  }

  private static concurrency(): number {
    let threads = 4;
    try {
      threads = SettingsStore.getInstance().maxThreads;
    } catch (e) {
      threads = 4;
    }
    // 直接跟设置里的线程数走（原来乘 2，默认 4 线程会跑到 8 并发）：
    // 分片本身很小，8 并发对速度提升有限，但网络+解码缓冲会明显增加功耗与发热。
    const want: number = Math.max(2, Math.min(MAX_CONCURRENCY_HL, threads));
    return want;
  }

  /**
   * 按“这次要拉的地址”现拼请求头：先取该地址所在域的 Cookie（浏览器在拉分片时
   * 自动带这个域的 Cookie；入队时只取了清单域 + 页面主域，分片如果在另一个 CDN 域上，
   * 那个域的 Cookie 从来没取过，段一拉就 403），再和任务自带的 Cookie 合并（分片域的优先）。
   * Sec-Fetch-Site 也按这个地址算（r75）。
   */
  private headersFor(task: DownloadTaskInfo, url: string): Record<string, string> {
    let cookies: string = sameSiteUrl(task.url, url) ? task.cookies : '';
    try {
      const urlCookies: string = webview.WebCookieManager.fetchCookieSync(url);
      if (urlCookies.length > 0) {
        cookies = HlsDownloader.mergeCookies(cookies, urlCookies);
      }
    } catch (e) {
      // 取不到就用任务自带的 Cookie
    }
    return HttpClient.buildDownloadHeaders(task.referer, cookies, task.additionalHeaders, url);
  }

  /** 合并两份 Cookie（同名以后者为准）。与 Grabber.mergeCookies 同逻辑，就地写一份以免成环。 */
  private static mergeCookies(first: string, second: string): string {
    const map: Map<string, string> = new Map<string, string>();
    for (const part of (first + ';' + second).split(';')) {
      const trimmed: string = part.trim();
      if (trimmed.length === 0) {
        continue;
      }
      const eq: number = trimmed.indexOf('=');
      if (eq <= 0) {
        continue;
      }
      const name: string = trimmed.substring(0, eq).trim();
      const value: string = trimmed.substring(eq + 1).trim();
      if (name.length > 0) {
        map.set(name, value);
      }
    }
    const out: string[] = [];
    map.forEach((v: string, k: string) => {
      out.push(`${k}=${v}`);
    });
    return out.join('; ');
  }

  /**
   * r514：拼「原生+会话头」一组的请求头。与 headersFor 的差别只在 Cookie 的
   * 新鲜度：headersFor 是「任务存的（入队快照）+ 目标域实时」，来源页域的
   * Cookie 一直用入队时那份——入队后用户又浏览过页面、站点重发过会话
   * Cookie 时就是旧的，只认浏览器会话的 CDN 拿旧 Cookie 照样 403。这一组
   * 把来源页域也换成实时值，合并顺序与 Grabber 入队时一致：任务存的打底
   * → 来源页域实时 → 目标域实时（后者优先）。Referer 用任务的来源页地址
   * （task.referer；任务上没有单独的 pageUrl 字段，就用它）；UA 明确钉在
   * 浏览器实际 UA 上（HttpClient.webUserAgent，BrowserLite 从
   * navigator.userAgent 抓回的那个；没抓到时用统一常量 DEFAULT_USER_AGENT，
   * 即日志里那串 Pixel 8 UA 的来源）。Cookie 的值绝不进日志，只回条数。
   */
  private sessionHeadersFor(task: DownloadTaskInfo, url: string): SessionHeaderSet {
    let cookies: string = sameSiteUrl(task.url, url) ? task.cookies : '';
    if (task.referer.length > 0 && sameSiteUrl(task.referer, url)) {
      try {
        const pageCookies: string = webview.WebCookieManager.fetchCookieSync(task.referer);
        if (pageCookies.length > 0) {
          cookies = HlsDownloader.mergeCookies(cookies, pageCookies);
        }
      } catch (e) {
        // 取不到就用任务自带的 Cookie
      }
    }
    try {
      const urlCookies: string = webview.WebCookieManager.fetchCookieSync(url);
      if (urlCookies.length > 0) {
        cookies = HlsDownloader.mergeCookies(cookies, urlCookies);
      }
    } catch (e) {
      // 取不到就用已合并的 Cookie
    }
    const headers: Record<string, string> =
      HttpClient.buildDownloadHeaders(task.referer, cookies, task.additionalHeaders, url);
    headers['User-Agent'] = HttpClient.webUserAgent.length > 0
      ? HttpClient.webUserAgent : DEFAULT_USER_AGENT;
    let cookieCount: number = 0;
    const cookieHeader: string = headers['Cookie'] ?? '';
    for (const part of cookieHeader.split(';')) {
      if (part.indexOf('=') > 0) {
        cookieCount++;
      }
    }
    return { headers: headers, cookieCount: cookieCount };
  }

  /** r514：经「原生+会话头」拉清单正文（fetchPlaylistText 里 Aria2 与原生之后、
   * 浏览器上下文链之前的一级）。附加了多少条 Cookie、成没成都打日志
   * （失败原因自带 HTTP 状态），供真机判断假设成败。 */
  private async fetchPlaylistViaSessionNative(playlistUrl: string, task: DownloadTaskInfo): Promise<string> {
    const session: SessionHeaderSet = this.sessionHeadersFor(task, playlistUrl);
    logInfo(`清单改走原生+会话头（已附加会话头：Cookie ${session.cookieCount} 条）: ${redactUrlForLog(playlistUrl)}`);
    const text: string = await HttpClient.fetchText(playlistUrl, session.headers);
    logInfo(`清单原生+会话头拉取成功: 正文 ${text.length} 字节`);
    return text;
  }

  /**
   * r514：经「原生+会话头」拉一个分片（单次尝试，成败由调用方处置）。
   * BYTERANGE 分片走 fetchRange、其余走带进度的整拉；进度累加与限速节流
   * 与 fetchSegmentAfterAria2 的原生重试段同口径。失败时把本次已计入的
   * 进度增量扣回（同原生重试段的做法）再抛错。
   */
  /** r589：Aria2 错误是不是 Range 不兼容。桥错误串格式（aria2_bridge.cpp
   * BuildFailureMessage）：「Aria2 下载失败(HTTP 416, 状态=.., 错误码=8[无法续传]..)」
   * 或「.., 原因: <aria2 原文>」——三口径任一命中即熔断。 */
  private static isAria2RangeIncompatible(errorText: string): boolean {
    const lower: string = errorText.toLowerCase();
    return errorText.indexOf('错误码=8') >= 0 ||
      errorText.indexOf('HTTP 416') >= 0 ||
      lower.indexOf('invalid range') >= 0 ||
      lower.indexOf('range not satisfiable') >= 0;
  }

  /** r605：Aria2 错误是不是 TLS 握手层失败（aria2 原文
   * 「SSL/TLS handshake failure: protocol error」，错误码=1）。只认
   * 握手文案，不把普通 errorCode=1（未知错误大类）一并熔断。 */
  private static isAria2TlsHandshakeError(errorText: string): boolean {
    const lower: string = errorText.toLowerCase();
    return lower.indexOf('handshake failure') >= 0 ||
      lower.indexOf('ssl/tls') >= 0 && lower.indexOf('protocol error') >= 0;
  }

  /** r751：清理过期的 Aria2 TLS 熔断记录，防 Map 无限增长。 */
  private pruneAria2TlsRecords(nowMs: number): void {
    const expiredCooldown: string[] = [];
    this.aria2TlsCooldownUntil.forEach((until: number, host: string): void => {
      if (until <= nowMs) {
        expiredCooldown.push(host);
      }
    });
    for (const host of expiredCooldown) {
      this.aria2TlsCooldownUntil.delete(host);
    }
    const expiredFail: string[] = [];
    this.aria2TlsFailHosts.forEach((ts: number, host: string): void => {
      if (nowMs - ts >= 300000) {
        expiredFail.push(host);
      }
    });
    for (const host of expiredFail) {
      this.aria2TlsFailHosts.delete(host);
    }
  }

  /** r605：某主机是否在 Aria2 TLS 熔断期内（到期顺手清账恢复试探）。 */
  private aria2TlsCooling(url: string): boolean {
    this.pruneAria2TlsRecords(Date.now());
    if (this.aria2TlsGlobalUntil > 0) {
      if (Date.now() < this.aria2TlsGlobalUntil) {
        return true;
      }
      this.aria2TlsGlobalUntil = 0;
      this.aria2TlsFailHosts.clear();
      logInfo('Aria2 TLS 全局熔断到期：恢复试探 Aria2 级');
    }
    const host: string = BrowserGateHosts.hostOf(url);
    if (host.length === 0) {
      return false;
    }
    const until: number | undefined = this.aria2TlsCooldownUntil.get(host);
    if (until === undefined) {
      return false;
    }
    if (Date.now() >= until) {
      this.aria2TlsCooldownUntil.delete(host);
      logInfo(`Aria2 TLS 熔断到期：主机 ${host} 恢复试探 Aria2 级`);
      return false;
    }
    return true;
  }

  /** r605：记一次同主机 Aria2 TLS 握手失败并开熔断（重复失败只续期
   * 不刷屏：已在熔断期内只更新截止时刻）。 */
  private noteAria2TlsFailure(url: string, errorText: string): void {
    if (!HlsDownloader.isAria2TlsHandshakeError(errorText)) {
      return;
    }
    const host: string = BrowserGateHosts.hostOf(url);
    if (host.length === 0) {
      return;
    }
    this.pruneAria2TlsRecords(Date.now());
    const wasCooling: boolean = this.aria2TlsCooling(url);
    this.aria2TlsCooldownUntil.set(host,
      Date.now() + HlsDownloader.ARIA2_TLS_COOLDOWN_MS);
    if (!wasCooling) {
      logWarn(`Aria2 TLS 熔断：主机 ${host} 握手失败（${errorText.substring(0, 120)}），` +
        `${Math.round(HlsDownloader.ARIA2_TLS_COOLDOWN_MS / 60000)} 分钟内清单/分片跳过 Aria2 级直接回落`);
    }
    // r618：跨主机升级全局熔断（见 aria2TlsFailHosts 注）
    const nowMs: number = Date.now();
    this.aria2TlsFailHosts.set(host, nowMs);
    let recent: number = 0;
    this.aria2TlsFailHosts.forEach((ts: number): void => {
      if (nowMs - ts < 300000) {
        recent++;
      }
    });
    if (recent >= 3 && nowMs >= this.aria2TlsGlobalUntil) {
      this.aria2TlsGlobalUntil = nowMs + 300000;
      logWarn(`Aria2 TLS 全局熔断：5 分钟内 ${recent} 个主机握手失败（疑 VPN/代理抖动），5 分钟内全主机跳过 Aria2 级直接回落`);
    }
  }

  /** r589：触发 BYTERANGE 熔断（每任务只打一行）。 */
  private tripByteRangeBreaker(task: DownloadTaskInfo, errorText: string): void {
    if (!this.byteRangeAria2DeadTasks.has(task.id)) {
      this.byteRangeAria2DeadTasks.add(task.id);
      logWarn(`BYTERANGE 熔断：Aria2 range 不兼容（${errorText.substring(0, 120)}），本任务后续 BYTERANGE 分片切原生精确 Range`);
    }
  }

  /** r813：精确区间拉取——缩短 206 子区间逐段续拉拼齐 */
  private static async fetchRangeExact(url: string, from: number, to: number,
    headers: Record<string, string>): Promise<ArrayBuffer> {
    const total: number = to - from + 1;
    const body: Uint8Array = new Uint8Array(total);
    let offset: number = from;
    while (offset <= to) {
      const buf: ArrayBuffer = await HttpClient.fetchRange(url, offset, to, headers);
      if (buf.byteLength <= 0 || buf.byteLength > to - offset + 1) {
        throw new Error(`Range 长度不符（区间 ${offset}-${to}，实际 ${buf.byteLength}）`);
      }
      body.set(new Uint8Array(buf), offset - from);
      offset += buf.byteLength;
    }
    return body.buffer as ArrayBuffer;
  }

  /** r589：BYTERANGE 分片原生精确 Range 拉取（fetchRange 校验 206+区间+
   * 长度），跳过 Aria2 整文件试探。请求头按任务隔离（headersFor）。 */
  private async fetchSegmentNativeRange(task: DownloadTaskInfo, seg: HlsSegment,
    spec: ByteRangeSpec, onBytes?: (task: DownloadTaskInfo) => void): Promise<ArrayBuffer> {
    const headers: Record<string, string> = this.headersFor(task, seg.uri);
    const buf: ArrayBuffer = await HlsDownloader.fetchRangeExact(
      seg.uri, spec.start, spec.start + spec.length - 1, headers);
    if (buf.byteLength !== spec.length) {
      throw new Error(`分片 BYTERANGE 长度不对: 要 ${spec.length}，得 ${buf.byteLength}`);
    }
    task.downloadedSize += buf.byteLength;
    if (onBytes) {
      onBytes(task);
    }
    await SpeedLimiter.getInstance().throttle(task.id, task.url, buf.byteLength);
    this.noteSegBodySource(task, seg.index, '原生Range(BYTERANGE)');
    return buf;
  }

  private async fetchSegmentViaSessionNative(task: DownloadTaskInfo, seg: HlsSegment,
    onBytes?: (task: DownloadTaskInfo) => void): Promise<ArrayBuffer> {
    const session: SessionHeaderSet = this.sessionHeadersFor(task, seg.uri);
    let lastReceived: number = 0;
    let counted: number = 0;
    try {
      let buf: ArrayBuffer;
      if (seg.byteRange.length > 0) {
        const parts: string[] = seg.byteRange.split('@');
        const len: number = parseInt(parts[0], 10);
        const off: number = parts.length > 1 ? parseInt(parts[1], 10) : 0;
        if (isNaN(len) || isNaN(off) || len <= 0 || off < 0) {
          throw new Error(`分片 BYTERANGE 非法: ${seg.byteRange}`);
        }
        buf = await HlsDownloader.fetchRangeExact(seg.uri, off, off + len - 1, session.headers);
        counted += buf.byteLength;
        task.downloadedSize += buf.byteLength;
        if (onBytes) {
          onBytes(task);
        }
      } else {
        buf = await HttpClient.fetchArrayBufferWithProgress(seg.uri, session.headers,
          (received: number): void => {
            const delta: number = received - lastReceived;
            lastReceived = received;
            if (delta > 0) {
              counted += delta;
              task.downloadedSize += delta;
              if (onBytes) {
                onBytes(task);
              }
            }
          });
        if (buf.byteLength > lastReceived) {
          counted += buf.byteLength - lastReceived;
          task.downloadedSize += buf.byteLength - lastReceived;
          if (onBytes) {
            onBytes(task);
          }
        }
      }
      await SpeedLimiter.getInstance().throttle(task.id, task.url, buf.byteLength);
      this.noteSegBodySource(task, seg.index, '原生+会话头');
      return buf;
    } catch (e) {
      task.downloadedSize = Math.max(0, task.downloadedSize - counted);
      throw HttpClient.normalizeError(e as Object);
    }
  }

  /** 走过一次 WebView 兜底的任务 id：CDN 拦原生是确定的，后面分片直接走 WebView，不再浪费时间原生重试。 */
  private webViewPreferredTasks: Set<string> = new Set<string>();
  /** r513：带嗅探正文的任务、且已有分片在 Aria2 与原生两条通道都吃 403 后，
   * 整段切到浏览器上下文的任务 id：后续批次/分片跳过 Aria2 批量与原生兜底、
   * 直走浏览器上下文链（fetchSegmentViaBrowserChain）。只在内存里记，
   * 与 webViewPreferredTasks 同寿命（进程内有效）。
   * r535：标记另落盘持久化（见 browserOnlyPersisted），start() 起步恢复
   * 进本集合——进程内语义不变，只是重启不再忘。 */
  private browserOnlyTasks: Set<string> = new Set<string>();
  /** r535：browserOnly 标记的落盘镜像：任务输出目录 → 该目录文件里记着
   * 的任务 id 集合（文件 .hls_browser_only_marks.json，HlsDownloader
   * 自管）。hlsDoneSegments 的载体是 DownloadStore 的任务记录（红线文件
   * 不动），故标记走这条旁路；按目录分文件是因为本类无 context、只能
   * 从 task.filePath 推目录（与 .hls_* 临时文件同口径）。 */
  private browserOnlyPersisted: Map<string, Set<string>> = new Map<string, Set<string>>();
  /** r535：已从磁盘载入过标记文件的目录（防每轮 start 重复读盘）。 */
  private browserOnlyPersistLoaded: Set<string> = new Set<string>();
  /** r535：已打过「证书放宽」明示日志的任务（每任务只打一次）。 */
  private utlsCertRelaxedLogged: Set<string> = new Set<string>();
  /** r523：本轮（本进程内）清单是经浏览器上下文链（浏览器页链或宿主链）
   * 才取回的任务 id——fetchPlaylistText 在那两条链任一级取到正文时记账。
   * 意义：Aria2/原生/原生+会话头拉清单已先全灭、只有浏览器上下文能取回，
   * 这本身就是「该 CDN 只认浏览器会话」的证据，与嗅探正文同等效力，
   * 作 fetchSegmentAfterAria2 打 browserOnly 标记的证据门之一（r522 真机：
   * 没带嗅探正文、start 时现拉清单的任务旧门恒假，打标永不发生、尾部
   * 旁听级被 browserOnly 门静默挡住）。只在内存里记，与 browserOnlyTasks
   * 同寿命；任务下轮重跑时会重新拉清单、重新记账，不依赖落库。 */
  private browserContextPlaylistTasks: Set<string> = new Set<string>();
  /** r523：打标证据门未过、已记过一次「未打标」日志的任务 id（防逐片刷屏）。 */
  private browserOnlyMarkDeniedLogged: Set<string> = new Set<string>();
  /** r555：打标被「普通路线已出活」否决、已记过一次日志的任务 id
   *（防逐片刷屏，见 markBrowserOnlyTask 的 r555 注）。 */
  private plainProofMarkDeniedLogged: Set<string> = new Set<string>();
  /**
   * r555：落盘 browserOnly 标记的复核名单——start() 起步从落盘记录恢
   * 复到标记的任务先入本集、**不**直接进 browserOnlyTasks：第一批分
   * 片按未打标的经典链走（复核批），第二批起步时按复核批的实际出活
   * 评估（见 fetchBatchSettled 入口）：普通路线出过活 → 标记不成立，
   * 当场摘标（内存+落盘同清）转直通；普通路线仍全灭 → 标记转正进
   * browserOnlyTasks、余下批次按已打标口径走。背景：r535–r554 的落
   * 盘标恢复是无条件全量信任，旧口径下被误标的普通站任务（双 403
   * 门误判）重启续传后永远困在浏览器机制里、补片全押宿主页面——
   * 2026-12-10 13:42 真机任务 1796878270547_12000 实证（来源页加载
   * 超时即补抓全灭）。真门控任务复核批必全灭、只晚一批进机制，代
   * 价有界。仅进程内记：同进程后续轮次 browserOnlyTasks 已有该任务
   * 时 restore 直接早退、不重复复核（见 restoreBrowserOnlyMark）。
   */
  private restoredMarkTasks: Set<string> = new Set<string>();
  /** r555：复核批已跑过的任务（评估在下一批起步做，见上）。 */
  private restoredMarkBatchRan: Set<string> = new Set<string>();
  /** r514：分片经「原生+会话头」取到过的任务 id：后续分片跳过 Aria2 批量/单片
   * 首试、整批直走会话头原生通道（fetchSegmentViaSessionNative）。该通道报错
   * （会话可能已失效）时当场摘标记、落回既有链路。只在内存里记，
   * 与 browserOnlyTasks 同寿命（进程内有效）。 */
  private sessionNativeTasks: Set<string> = new Set<string>();
  /** r589：BYTERANGE 任务级熔断——Aria2 命中 errorCode=8/416/Invalid range
   * 的任务 id：后续 BYTERANGE 分片/init 直接原生精确 Range，不再每批试
   * Aria2 等超时。任务级内存状态，不落库；取消时清理，暂停保留给续传。 */
  private byteRangeAria2DeadTasks: Set<string> = new Set<string>();
  /** r579：普通任务（未打 browserOnly 标记）在兜底尾巴经 uTLS 直拉
   * 取到过分片的任务 id：后续分片/整批直走 uTLS，跳过 Aria2+原生
   * 的 TLS 握手失败试错（2026-12-11 15:06 phncdn 实证：Aria2
   * SSL/TLS handshake failure、原生 Internal error，旧链无 uTLS
   * 兜底、逐片重复撞）。该通道报错即摘标记落回既有链。仅内存。 */
  private utlsPreferredTasks: Set<string> = new Set<string>();
  /** r515：回前台续传时 WebView 重新挂载滞后于 onForeground，浏览器上下文
   * 通道入口先等挂载（上限 12 秒，等待机制在 WebViewFetcher.waitUntilReady：
   * 500ms 一探、真后台不等待、等满过短时间内不重复等满）。 */
  private static readonly WEBVIEW_REMOUNT_WAIT_MS: number = 12000;
  /** r516：旁听会话里等单片抄到的上限（扫掠按序推进，问到的片总在前沿附近）。
   * r602：180 秒 → 45 秒。2026-12-14 真机：回落片 97–101 排在扫掠前沿
   * （76）之后 20 余片，4 路工人各等满 180 秒、整批 306 秒才结算，
   * 而这几片后来补片秒抄到（会话一直在抄、只是还没轮到）。等满 45 秒
   * 即按挂起结算、批次先行流转，扫掠继续抄、补片泵随后秒收——等待
   * 本身不产生新信息，45 秒足够覆盖正常排队（扫掠约 5–15 秒/片）。 */
  private static readonly PASSIVE_WAIT_MS: number = 45000;
  /** r602：浏览器链回落段的部分结算时限——回落开始后此时长仍未结算的
   * 片先按挂起转入挂起集、批次不等它们（已就绪片立即写盘/暂存、后续
   * 批继续推进）；在途片独立异步收口，迟到成功直接落暂存并摘挂起，
   * 不再阻塞批屏障。取 40 秒：短于单片旁听上限 45 秒，慢片在批结算
   * 后数秒内多半自然落定进暂存，补片泵甚至不必出手。 */
  private static readonly BROWSER_FB_PARTIAL_MS: number = 25000; // r606：40s→25s，双任务长尾下批屏障陪等更短（11:04 批结算 84s）
  /** r605：Aria2 拉清单的单级时限——清单正文至多几百 KB，正常秒回；
   * 旧口径吃满设置 connect-timeout/timeout（默认各 60 秒）+ max-tries
   * 重试，切网后代理 fake-ip（198.18.0.0/15）链路握手卡死一轮就是
   * 17.7 秒才回 protocol error（2026-12-14 10:50:34–10:50:52 实证），
   * 后面原生/会话头/宿主各级全在陪等。10 秒未回即取消本级快速回落；
   * fake-ip 段本身不判错（代理环境正常形态），只收紧等待。 */
  private static readonly ARIA2_PLAYLIST_TIMEOUT_MS: number = 10000;
  /** r605：同主机 Aria2 TLS 握手失败的熔断时长——握手 protocol error
   * 是链路/指纹层拒绝（切网后旧连接、代理节点抽风、源站按指纹拒），
   * 短时内对同主机再试 Aria2 只会再烧一轮握手等待；熔断期内清单与
   * 分片批直接跳过 Aria2 级走既有回落链（原生/会话头/uTLS/旁听），
   * 到期自动恢复试探。10 分钟覆盖一次切网/代理抖动窗口。 */
  private static readonly ARIA2_TLS_COOLDOWN_MS: number = 600000;
  /** r605：主机 → Aria2 TLS 熔断截止时刻（进程内，见上） */
  private aria2TlsCooldownUntil: Map<string, number> = new Map<string, number>();
  /** r618：VPN/代理 fake-ip 抖动时握手失败跨主机普遍发生，逐主机熔断
   * 要每个新主机各烧一轮。5 分钟内 ≥3 个不同主机握手失败→全局 Aria2
   * TLS 熔断 5 分钟（全主机跳 Aria2 级走回落），到期自动恢复试探。 */
  private aria2TlsFailHosts: Map<string, number> = new Map<string, number>();
  private aria2TlsGlobalUntil: number = 0;
  /** r606：全局接管预算——正在跑接管池的任务集。双任务各 8 路+对冲
   * =20 路打同类源站令牌桶+本机网络，单片 30–72s 长尾（11:02–11:04
   * 实证）；多任务时每任务有效并发减半（下限 2）、对冲收紧（20s 起、
   * 封顶 1），单任务不变。 */
  private static takeoverPoolTasks: Set<string> = new Set<string>();
  /** r607/r608：全局预算生效行去重——r607 按任务记账+批尾池回落到
   * 单任务即清账，双任务批次交错时每批尾都清、下一批重打（11:22:06/
   * 08 连打 3 次实证）。r608 改全局单标志：同一并行期只打一次，池
   * 彻底空（无接管任务）才清账，下轮并行重新打 */
  private static budgetNotified: boolean = false;
  /** r609：池回落到 ≤1 的时刻——批间结算间隙池会短暂变单/空，立即
   * 清账会同轮重打（r607 教训）；永不清账则 A 常驻、B 退出、C 迟到
   * 加入的新并行期少打。15s 宽限：间隙内重入并行视为同一期不重打，
   * 超宽限再入并行视为新一期重新打。0=当前并行中/未记账 */
  private static budgetSingleSinceMs: number = 0;
  private static readonly BUDGET_RENOTIFY_GRACE_MS: number = 15000;
  /** r607/r612：清单宿主链路线记忆已移 BrowserGateHosts 落盘
   * （playlistFetchRoute，与前置链记忆同口径）；r608 前置链记忆同。
   * 原进程内 Map 被重启清账，字段已删 */
  /** r608：最近一次 fetchPlaylistViaUtls 失败是否 403（前置链记账判读） */
  private lastPlaylistUtls403: boolean = false;
  /** r546：旁听单片等待改切片轮询的单片时长——每片时限到点先过漏接
   * 看门狗判读，再决定继续等还是转宿主路径补抓（总上限仍 PASSIVE_WAIT_MS）。 */
  private static readonly PASSIVE_WAIT_SLICE_MS: number = 15000;
  /** r546：漏接看门狗阈值——等待超过此时长、且序号更大的片已被旁听
   * 抄到（播放器已越过本片），判本片漏接。扫掠单步等收获上限 20 秒，
   * r602 起 30 秒（须小于单片等待上限 45 秒才赶得上判读）。 */
  private static readonly PASSIVE_MISS_THRESHOLD_MS: number = 30000;
  /** r546：漏接错误的统一前缀（fetchSegmentViaPassiveSniff 抛、浏览器
   * 链据此在落页面级 WebView 各级之前先转常驻宿主路径定点补抓）。 */
  private static readonly SEGMENT_MISSED_PREFIX: string = '分片漏接：';
  /** r516：任务的完整分片表（start() 解析后登记；旁听建会话要全表与时长
   * 做跳播扫掠，start() 退出时清）。 */
  private playlistSegments: Map<string, HlsSegment[]> = new Map<string, HlsSegment[]>();
  /** r516：旁听已被判死的任务（本进程内）：会话建不起来、扫掠覆盖不全或
   * getResponseBody 不可用——后续分片直接跳过旁听级，不再逐片重试。
   * r552：判死分两等——本集是「软判死」（会话级瞬时故障攒的），会话已
   * 不在场时可由 passiveSniffAllowed 摘除重开；结构性判死（BYTERANGE）
   * 进 passiveHardDeadTasks、永不复活。 */
  private passiveDeadTasks: Set<string> = new Set<string>();
  /** r552：旁听结构性判死（BYTERANGE：按地址匹配必串片，与会话状态
   * 无关）——复活判读对它一律放行不过。 */
  private passiveHardDeadTasks: Set<string> = new Set<string>();
  /** r532：uTLS 直拉级已被判死的任务（本进程内）：累计 3 片失败、桥不可用
   * 或 BYTERANGE 清单——后续批次直接跳过本级、整段走既有浏览器链。 */
  private utlsDeadTasks: Set<string> = new Set<string>();
  /** r532：uTLS 直拉级累计失败片数（按任务计；满 3 即判死本级）。 */
  private utlsFailCounts: Map<string, number> = new Map<string, number>();
  /** r532：uTLS 直拉级已打过「本级启动」日志的任务（防逐批刷屏）。 */
  private utlsStartedTasks: Set<string> = new Set<string>();
  /** r539：本轮经 host 标记入场的任务（清单 host 命中全局 BrowserGateHosts）：
   * 跳过 Aria2/原生/独立 uTLS 三级试错与清单原生链，直入浏览器上下文
   * （旁听热身 + 探针）。只是入口顺序的弱提示，与 browserOnlyTasks 的
   * 区别：任务级标记要靠本轮流程里的既有证据门照常挣，挣到即升级为
   * 正式打标任务（两个集合可同时在）。进程内有效（每轮 start 按 host
   * 标重新判定，不落盘到任务侧）。 */
  private hostGateTasks: Set<string> = new Set<string>();
  /** r539：直拉接管状态（任务 id → 状态）：探针结论成立后由
   * maybeStartTakeover 建立，runTakeoverPool 消费；判死进
   * takeoverDeadTasks、本进程内不再接管（防与旁听来回横跳）。 */
  private takeoverStates: Map<string, TakeoverState> = new Map<string, TakeoverState>();
  /** r539：接管已被判死的任务（本进程内）：整段退回旁听/浏览器链。
   * r552：判死不再是终身——新一轮 start 起步复位（见 start 头部），
   * 同轮内则靠判死后刷新的探针结论复活（见 maybeStartTakeover）。 */
  private takeoverDeadTasks: Set<string> = new Set<string>();
  /** r552：接管判死时刻（任务 id → 毫秒）：与探针结论落账时刻对账，
   * 只有死亡之后跑出的新结论才许复活接管。 */
  private takeoverDiedAtMs: Map<string, number> = new Map<string, number>();
  /** r532：uTLS 直拉级按任务的进度记账（速率日志与整片完成行用）。 */
  private utlsProgress: Map<string, UtlsLevelProgress> = new Map<string, UtlsLevelProgress>();
  /** 出现 403 之后进“慢速模式”的任务：并发降到 1、批间加延时，避免把 CDN 的限速/风控越惹越凶 */
  private slowTasks: Set<string> = new Set<string>();
  /** 每条任务只记一次“限速/风控”日志，别把日志刷满 */
  private rateLimitLogged: Set<string> = new Set<string>();
  /** r561：浏览器上下文批量结算的连续零进展批计数（日志抽稀用）——全挂起
   * 时每批 0/4 一秒刷约 244 行（2026-12-11 09:23 真机），只打首批 +
   * 每 50 批汇总 + 恢复进展时汇总，结算逻辑本身不动。 */
  private zeroBatchStreak: number = 0;
  /**
   * r543：挂起集（任务 id → 分片序号集）：分片本身没问题、只是浏览器
   * 组件在后台被系统分离、无路可走——不判任务失败，先挂起，任务的
   * 网络路径继续，回前台后补抓（见 parkSegment / start 的补片段）。
   * 只在内存里记：进程重启后挂起片按 hlsDoneSegments 未写盘自然重下，
   * 与「预取未写不算已下」的既有口径一致。
   */
  private parkedSegs: Map<string, Set<number>> = new Map<string, Set<number>>();
  /** r549：本轮补片一级旁听死于内部文件类错误的任务集——fillParkedOnce
   * 据此把该轮该片记为非真尝试，不烧尾段安全阀。每轮 fetchParkedSegment
   * 入口清零、一级 catch 置位。 */
  private parkedInternalRounds: Set<string> = new Set<string>();
  /** r550：写盘真相旁路文件写失败已打过日志的任务（逐片写盘都会重试
   * 落盘，失败日志只打一次防刷屏；进程内有效）。 */
  private writeTruthWarned: Set<string> = new Set<string>();
  /** r543：每任务最近一次挂起错误（前景补抓空转兜底时按原错误收尾用） */
  private parkedErrors: Map<string, Error> = new Map<string, Error>();
  /**
   * r543：暂存集（任务 id → 分片序号 → 暂存文件路径）：挂起片之前的
   * 写盘必须按序，挂起片之后已拉到的分片先落暂存文件
   * （.hls_spool_<任务id>_<序号>.tmp，与 Aria2 批量临时文件同目录同
   * 规矩），缺口补齐后按序冲刷进成品文件。进程内有效；进程重启后
   * 暂存文件成孤儿（同 .hls_aria2_seg 旧口径），分片按未写盘重下。
   */
  private spoolSegs: Map<string, Map<number, string>> = new Map<string, Map<number, string>>();
  /** r543：最近一次 fetchBatchSettled 内被转挂起的分片批内下标
   * （任务 id → 批内下标集）：fetchBatchSettled 写、start 读后即清 */
  private batchParked: Map<string, Set<number>> = new Map<string, Set<number>>();
  /**
   * r543：后台分离短路闩（任务 id 集）：本进程内已实证「应用在后台、
   * 浏览器链无路」的任务，后续批次的浏览器链调用先查前台状态——仍在
   * 后台就直接按挂起结算，不再逐片跑满浏览器链各级超时（一片的链路
   * 超时叠加可达约 97 秒，2026-12-10 真机长挂批）；回前台后闩自动
   * 失效（判定处每次都现查 isAppForeground）。
   */
  private parkLatchTasks: Set<string> = new Set<string>();
  /** r543：start() 按轮登记的挂起待补回调（任务 id → 回调），轮末注销 */
  private parkedCallbacks: Map<string, (waiting: boolean) => void> =
    new Map<string, (waiting: boolean) => void>();

  /** 是不是 HTTP 403（CDN 按 TLS 指纹拦原生客户端的症状）。 */
  private static is403(e: Error): boolean {
    return e.message.indexOf('HTTP 403') >= 0;
  }

  /** 把抛出的东西转成可读字符串：Error 取 message；字符串直接用；其余对象 JSON.stringify。
   * 避免日志里出现 [object Object]。ArkTS 不许用 unknown、也不许用对象字面量当类型，
   * 所以不去抠对象的 message 字段，只分这三档。 */
  private static errorText(e: Object | string): string {
    if (e instanceof Error) {
      return e.message;
    }
    if (typeof e === 'string') {
      return e;
    }
    try {
      return JSON.stringify(e);
    } catch (err) {
      return '未知错误';
    }
  }

  /** 签名地址是不是可能过期了：403，或者分片下到一半被掐断（Transferred a partial file）。
   * 有些站 auth_key 过期后不回 403，而是直接掐断连接——只认 403 的话，重拉清单拿新地址的
   * 兜底就永远触发不了，3 次重试用的全是同一条旧地址。 */
  private static isStaleUrlError(e: Error): boolean {
    if (HlsDownloader.is403(e)) {
      return true;
    }
    const m: string = e.message.toLowerCase();
    return m.indexOf('partial file') >= 0 || m.indexOf('unexpected eof') >= 0 ||
      m.indexOf('transfer closed') >= 0 || m.indexOf('connection closed') >= 0;
  }

  /**
   * r550：续传/重试入口的「计数-文件一致性校验」（每轮 start 只跑一次，
   * 不进热路径）。背景：落盘的 hlsDoneSegments 在暂存模式下不是严格写盘
   * 前缀——2026-12-10 真机实证：分片 1690 从未写盘、计数却涨到 1972，
   * 旧续传盲信计数走 alreadyDone/高位续传，点重试即「假完成」（合并出
   * 的文件在 1690 处缺一片）。校验口径：续传点必须 grounded 在写盘真相
   * 上，取 min(落盘计数, 写盘真相)，不符就按下者纠正落盘字段再续。
   * 真相来源两级：
   * 1) 写盘真相旁路文件（r550 起 writeOneBuf 顺序写盘后逐片落盘）：
   *    任务/清单指纹对得上、真相字节不超过文件大小、计数不小于真相
   *    片数时采用（计数与真相一致的干净任务全程无感、无日志）。
   * 2) 无旁路真相的老任务：盘上暂存孤儿（.hls_spool_<任务id>_<序号>.tmp）
   *    都是「已拉到但因缺口没写盘」的分片，缺口必在孤儿最小下标之前。
   *    陷阱：直接按最小下标续会把缺口片本身再跳过（一片之差）——候选
   *    缺口取最小下标减一；再用字节对账坐实：文件大小减去全部孤儿字节
   *    应恰是真实前缀长度，且文件在该偏移处的内容须与孤儿原件（缺口
   *    后第一片）逐字节一致（缺口后的分片曾被误写进文件尾部、内容按
   *    批序排列时才成立）。核对不过一律退回旧口径，不拿推断冒险。
   *    加密清单不走本级（暂存原件是密文、与写盘后明文对不上账）。
   */
  private async validateResumeTruth(task: DownloadTaskInfo, segments: HlsSegment[],
    playlistKey: string, samePlaylist: boolean): Promise<void> {
    if (!samePlaylist || task.hlsDoneSegments <= 0) {
      return;
    }
    let fileSize: number = 0;
    try {
      const st: fs.Stat = fs.statSync(task.filePath);
      if (st.size <= 0) {
        return;
      }
      fileSize = st.size;
    } catch (e) {
      return;
    }
    const store: DownloadStore = DownloadStore.getInstance();
    const applyCorrection = async (segs: number, bytes: number): Promise<void> => {
      task.hlsDoneSegments = segs;
      task.hlsBytesDone = bytes;
      await store.updateHlsProgress(task.id, segs, bytes);
      this.persistWriteTruth(task, segs, bytes, playlistKey);
    };
    // 一级：写盘真相旁路文件
    const truth: HlsWriteTruth | null = this.loadWriteTruth(task);
    // r585：写盘真相里可能是旧格式指纹——samePlaylist 已成立（总数迁移
    // 判定通过）时，旧格式且总数一致同样采信真相，不因格式升级丢校验
    if (truth && (truth.playlistKey === playlistKey ||
      HlsDownloader.isLegacyPlaylistKey(truth.playlistKey, segments.length))) {
      if (truth.writtenBytes <= fileSize && task.hlsDoneSegments >= truth.writtenSegments) {
        if (truth.writtenSegments !== task.hlsDoneSegments ||
          truth.writtenBytes !== task.hlsBytesDone) {
          logWarn(`HLS 续传校验：落盘计数 ${task.hlsDoneSegments} 片/${task.hlsBytesDone} B 与写盘真相 ${truth.writtenSegments} 片/${truth.writtenBytes} B 不符，按写盘真相从第 ${truth.writtenSegments} 片续（文件将截断到 ${truth.writtenBytes} B）`);
          await applyCorrection(truth.writtenSegments, truth.writtenBytes);
        }
        return;
      }
      if (truth.writtenBytes > fileSize) {
        // 残余 2206：写盘字节超过文件大小，计数与真相都不可信；直接清零
        // 整任务重下，绝不落入孤儿推断保留旧计数后 APPEND 续写丢数据。
        logWarn(`HLS 续传校验：写盘真相字节 ${truth.writtenBytes} B 超过文件大小 ${fileSize} B，计数不可信，整任务重下`);
        await applyCorrection(0, 0);
        return;
      }
      logWarn(`HLS 续传校验：写盘真相与落盘计数/文件大小自相矛盾（真相 ${truth.writtenSegments} 片/${truth.writtenBytes} B，计数 ${task.hlsDoneSegments} 片，文件 ${fileSize} B），改走暂存孤儿推断`);
    }
    // 二级：暂存孤儿推断（老任务无旁路真相时）
    if (segments.some((s: HlsSegment): boolean => s.keyUri.length > 0)) {
      return;
    }
    const prefix: string = `.hls_spool_${task.id}_`;
    const spoolSizes: Map<number, number> = new Map<number, number>();
    // r631：新临时子目录 + 历史平铺目录都扫（升级前暂存孤儿仍可推断续传）
    for (const dir of [TempDirs.taskTempDir(task), TempDirs.legacyDirOf(task)]) {
    try {
      const names: string[] = fs.listFileSync(dir);
      for (const name of names) {
        if (!name.startsWith(prefix) || !name.endsWith('.tmp')) {
          continue;
        }
        const idxText: string = name.substring(prefix.length, name.length - 4);
        const idx: number = parseInt(idxText, 10);
        if (isNaN(idx) || idx < 0 || idx >= segments.length) {
          continue;
        }
        try {
          const sst: fs.Stat = fs.statSync(`${dir}/${name}`);
          if (sst.size > 0 && !spoolSizes.has(idx)) {
            spoolSizes.set(idx, sst.size);
          }
        } catch (e2) {
          // 单个孤儿读不到不阻塞推断
        }
      }
    } catch (e) {
      // 单个目录读不到不阻塞另一目录的孤儿推断
    }
    }
    if (spoolSizes.size === 0) {
      return;
    }
    let minSpool: number = -1;
    let maxSpool: number = -1;
    let spoolBytes: number = 0;
    spoolSizes.forEach((size: number, idx: number): void => {
      if (minSpool < 0 || idx < minSpool) {
        minSpool = idx;
      }
      if (idx > maxSpool) {
        maxSpool = idx;
      }
      spoolBytes += size;
    });
    // 候选缺口 = 孤儿最小下标的前一片（缺口片本身没有暂存文件，按最小
    // 下标续传会把它再跳过——本单的陷阱警告）。计数必须声称越过了缺口
    // 与全部孤儿，状态才与「计数冒进」自洽，否则不推断。
    const gap: number = minSpool - 1;
    if (gap < 0 || task.hlsDoneSegments <= gap || task.hlsDoneSegments < maxSpool + 1) {
      return;
    }
    const prefixBytes: number = fileSize - spoolBytes;
    if (prefixBytes <= 0) {
      return;
    }
    // 逐字节坐实：文件在 prefixBytes 处应恰是孤儿原件（缺口后第一片）
    // 的内容——缺口后分片曾按批序误写进文件尾部时才对得上；对不上就
    // 说明盘上状态与推断模型不符，退回旧口径。
    const firstSpoolSize: number | undefined = spoolSizes.get(minSpool);
    if (firstSpoolSize === undefined) {
      return;
    }
    let verified: boolean = false;
    try {
      const spoolBuf: ArrayBuffer = HlsDownloader.readSpoolBuf(
        HlsDownloader.spoolPathExisting(task, minSpool));
      const tailBuf: ArrayBuffer = new ArrayBuffer(firstSpoolSize);
      const tf: fs.File = fs.openSync(task.filePath, fs.OpenMode.READ_ONLY);
      try {
        readFullyExact(tf.fd, tailBuf, firstSpoolSize, prefixBytes);
      } finally {
        fs.closeSync(tf);
      }
      const a: Uint8Array = new Uint8Array(spoolBuf);
      const b: Uint8Array = new Uint8Array(tailBuf);
      verified = a.length === b.length;
      for (let i: number = 0; verified && i < a.length; i++) {
        if (a[i] !== b[i]) {
          verified = false;
        }
      }
    } catch (e) {
      verified = false;
    }
    if (!verified) {
      logWarn(`HLS 续传校验：暂存孤儿（最小下标 ${minSpool}）未能通过逐字节核对，盘上状态与推断模型不符，按落盘计数原口径续传`);
      return;
    }
    logWarn(`HLS 续传校验：文件偏移 ${prefixBytes} B 处与首个暂存孤儿（下标 ${minSpool}）逐字节核对一致，但无法确定真实前缀片数，为避免跳过连续缺片，整任务重新下载`);
    await applyCorrection(0, 0);
    // 孤儿原件已完成使命：本进程内存暂存表为空时（重启后）直接清盘，
    // 防下一轮推断被陈旧孤儿干扰；同进程续传（内存表非空）时文件是
    // 活状态，由 start 的跨轮对账按新续传点取舍、复用 ≥ 缺口的暂存片
    if ((this.spoolSegs.get(task.id)?.size ?? 0) === 0) {
      spoolSizes.forEach((_size: number, idx: number): void => {
        try {
          fs.unlinkSync(HlsDownloader.spoolPathOf(task, idx));
        } catch (e) {
          // 删不掉不阻塞
        }
        try {
          fs.unlinkSync(`${TempDirs.legacyDirOf(task)}/.hls_spool_${task.id}_${idx}.tmp`);
        } catch (e) {
          // 历史位置没有就不管
        }
      });
    }
  }

  /** r516：一轮 start 结束时收尾旁听（拆会话 + 清分片表登记）。各出口都调，
   * 没有会话时是空操作。 */
  private endPassive(taskId: string): void {
    CdpPassiveSniffer.stopSession(taskId);
    this.playlistSegments.delete(taskId);
    this.passiveSegmentInfoCache.delete(taskId);
  }

  /** 执行一个 HLS 任务：解析 → 下载 → 解密 → 合并 */
  async start(task: DownloadTaskInfo, hooks: HlsHooks): Promise<void> {
    const store: DownloadStore = DownloadStore.getInstance();
    // r456：开一轮先换新的 Aria2 取消键（任务id#代次）。本轮所有 Aria2 分片
    // 都带此键，暂停/取消按它一键全断；上一轮残留的在途调用带的是旧键，
    // 只会被旧键的取消命中（暂停时已发过），不会误伤本轮。
    this.runCounter++;
    const prevRunKey: string | undefined = this.runKeys.get(task.id);
    if (prevRunKey !== undefined) {
      this.netSwitchInterruptedKeys.delete(prevRunKey);
    }
    this.runKeys.set(task.id, `${task.id}#${this.runCounter}`);
    this.resetFlags(task.id);
    // r535：恢复落盘的 browserOnly 标记（应用重启后续传的已打标任务
    // 直接按已打标顺序起步，不再重付发现/退避代价）
    this.restoreBrowserOnlyMark(task);
    // r539：host 标记入场判定（清单 host 命中全局标记 → 本轮跳过试错
    // 级、直入旁听热身+探针；任务级标记已恢复时以任务级为准）
    this.restoreHostGateMark(task);
    // r707：恢复落盘探针配方——应用重启/进程重建后内存 verdict 丢失，
    // 把上轮实证的 P7/P1 配方 seed 回静态结论表，令本轮批次边界直接建
    // 接管状态、跳过「独立 uTLS 403 三连败 + 旁听重跑探针」整轮（2026-12-13
    // 15:08 真机日志那一轮白耗即此因）。配方撞 403 判死会被删盘，下轮
    // 自动重跑探针挣新配方，不固化过期结论。
    this.restoreTakeoverRecipe(task);
    // r552：路线判死轮界复位——接管/旁听的软判死是「上一轮」的结论，
    // 不是终身判决：判死多由瞬时故障攒下（接管三振混着单片地址失效
    // 与一次 body 超时、旁听扫掠卡在别的分片连坐等待者），新一轮
    // （自动重试/手动重试/回前台续传）起步先复位，本轮重新判读——
    // 路线真死了会在本轮内按原口径重新判死（轮内防横跳不变），活
    // 着就直接复活。旧口径下判死永不撤销：2026-12-10 11:40 回前台
    // 续传时热身→探针→接管的正路在起步就被堵死，只剩老逐片链撞浏
    // 览器分离、三轮自动重试原样重演终判 FAILED。uTLS 独立级判死
    // 维持进程内口径（r534 防环根基）；旁听硬判死（BYTERANGE）是
    // 清单结构属性、同样不复位。
    const hadTakeoverDead: boolean = this.takeoverDeadTasks.delete(task.id);
    const hadPassiveDead: boolean = this.passiveDeadTasks.delete(task.id);
    this.takeoverDiedAtMs.delete(task.id);
    if (hadTakeoverDead || hadPassiveDead) {
      logInfo(`HLS：任务 ${task.id} 新一轮起步，路线判死标记复位（接管=${hadTakeoverDead ? '曾判死' : '无'}、旁听=${hadPassiveDead ? '曾判死' : '无'}），热身/探针/接管重新判读`);
    }
    // r543：登记本轮挂起待补回调（HlsDownloader 内部只经 setParkedWait
    // 上报、引擎侧去重落卡面）；本轮各出口统一经 exitRound 清状态注销
    this.parkedCallbacks.set(task.id, (waiting: boolean): void => {
      if (hooks.onParkedWait) {
        hooks.onParkedWait(task, waiting);
      }
    });
    // r553：本轮存活标志——补抓异步泵（见 kickRefillPump）靠它收口：
    // 本轮任一出口经 exitRound 后，泵不再起新一轮补抓（在途的那一轮
    // 是有界单轮、落片仍走暂存不写文件，见泵注）。
    let refillRoundAlive: boolean = true;
    const exitRound = (): void => {
      refillRoundAlive = false;
      this.setParkedWait(task, false);
      this.parkedCallbacks.delete(task.id);
    };
    // r390：按用户决定去掉 r228 的 FFmpeg 整流预检——该路线在实际站点上必失败
    //（网络输入补完 extradata 后无法 seek 回开头，且另见 4XX/数据无效），每次
    // 起步/续传白耗约 20 秒；起步直接走分段流程（成品经本地重封装转 MP4，与原
    // 路线一致）。tryFfmpegHls 本体一并删除，FfmpegBridge.downloadHls 保留未动、
    // 随时可恢复。
    // r89：不断点续传了。每次重跑不再无条件截断：先解析清单，再看库里记的
    // hlsDoneSegments——有已完成分片且文件还在，就跳过已下分片、续写文件；
    // 否则才从头写。挂后台回来、应用被杀、断网重连都不再丢已下的几十 MB。
    // r634：SAMPLE-AES 自研 CTR 解密终局失败时 FFmpeg 本地清单兜底要用
    // 本轮清单（刷新后同步更新，见 refreshPlaylist 处）
    let playlistForFallback: HlsPlaylist | null = null;
    try {
      let playlist: HlsPlaylist;
      let usedStoredBody: boolean = false;
      // r513：任务是否带嗅探捕获的清单正文（落库字段，引擎起任务前已按需加载）。
      // 带正文的任务全程以正文为准：初次、续传、重试都不重拉清单。
      const bodyTask: boolean = task.playlistText.length > 0;
      if (bodyTask) {
        // 嗅探时浏览器已经拉到清单正文：直接用它解析
        logInfo('HLS：使用嗅探到的清单正文解析');
        playlist = await this.parsePlaylistContent(task.playlistText, task.url, task);
        usedStoredBody = true;
      } else {
        playlist = await this.parsePlaylist(task.url, task);
      }
      // r154（1DM 的做法）原本在这里续传时重拉一次清单拿新地址；
      // r513（用户定）起：带正文的任务以正文为准、续传不重拉——重拉会被
      // 只认浏览器会话的 CDN 403 或回空正文，反而把任务误判成
      // 「播放列表为空」（2026-12-05 真机日志）。无正文的任务本轮刚现拉过
      // 清单、同样不需要在这里刷新；refreshPlaylist 只剩无正文任务在
      // 分片 403 时的兜底（见下载循环），逻辑不变。
      if (task.hlsDoneSegments > 0 && usedStoredBody) {
        logInfo(`HLS 续传：复用嗅探清单正文，从第 ${task.hlsDoneSegments} 个分片续下（不重拉清单）`);
      }
      playlistForFallback = playlist;
      let segments: HlsSegment[] = playlist.segments;
      if (segments.length === 0) {
        throw new Error('播放列表中没有分片');
      }
      // r614：独立音轨清单地址落任务 audioUrl（既有落库字段，DownloadStore
      // 无需改表）——续传时正文可能只剩变体清单、主清单音轨信息不在，
      // 靠落库值恢复；本轮解析出新音轨则覆盖。合并成功后清掉（防重复合并）。
      if (playlist.audioUrl.length > 0 && task.audioUrl !== playlist.audioUrl) {
        task.audioUrl = playlist.audioUrl;
        await store.updateTask(task);
        logInfo(`独立音轨：音轨清单已落任务（${playlist.audioName}），视频下完后合并`);
      } else if (playlist.audioUrl.length === 0 && task.audioUrl.length > 0) {
        logInfo('独立音轨：本轮清单未带音轨信息，沿用任务落库的音轨清单续合并');
      }
      // r516：登记全表，旁听建会话时取用（start() 各出口经 endPassive 清理）
      this.playlistSegments.set(task.id, segments);
      this.sampleAesInitByTask.set(task.id,
        playlist.initUri.length > 0 ? `${playlist.initUri}\n${playlist.initByteRange}` : '');
      // fMP4：成品是 MP4 不是 TS，文件名改叫 .mp4（建任务时清单还没拉到、不知道是 fMP4 的，在这里改）。
      if (playlist.initUri.length > 0 && task.filePath.toLowerCase().endsWith('.ts')) {
        // 改名也要查重：同名 .mp4 可能是别的任务或上一轮的残留，直接覆盖会把别人的文件写掉
        let mp4Name: string = task.fileName.substring(0, task.fileName.length - 3) + '.mp4';
        let mp4Path: string = task.filePath.substring(0, task.filePath.length - 3) + '.mp4';
        const dir: string = task.filePath.substring(0, task.filePath.lastIndexOf('/'));
        const base: string = mp4Name.substring(0, mp4Name.length - 4);
        let n: number = 1;
        while (HlsDownloader.fileExists(mp4Path) && mp4Path !== task.filePath && n <= 999) {
          mp4Name = `${base} (${n}).mp4`;
          mp4Path = `${dir}/${mp4Name}`;
          n++;
        }
        if (HlsDownloader.fileExists(mp4Path) && mp4Path !== task.filePath) {
          mp4Name = `${base} (${Date.now()}_${Math.floor(Math.random() * 1000000)}).mp4`;
          mp4Path = `${dir}/${mp4Name}`;
        }
        task.fileName = mp4Name;
        task.filePath = mp4Path;
        await store.updateTask(task);
        logInfo(`fMP4 流，成品改叫 .mp4: ${mp4Path}`);
      }
      // 记下是否加密（列表页/诊断用；密钥本身只留在内存 keyCache 里，不落库）
      task.isM3u8Encrypted = segments.some((seg: HlsSegment) => seg.keyUri.length > 0);
      // 续传点（r91 起）：
      // 1) 清单指纹要和库里记的一致——换变体 / 换 CDN / 插广告分片都算换了内容，必须整任务重来，
      //    否则会把另一条流的分片追加到旧文件后面，产出花屏文件却显示“完成”。
      // 2) 文件还在时，按库里记的“已落盘字节”把文件截断到该长度：
      //    分片是整段写盘的，上一次可能在 writeSync 与落库之间被杀，文件末尾留着半截分片，
      //    不截断就续写会把这段重复数据夹在中间。
      // 3) 分片数已经等于清单长度（写完最后一片就挂了）直接算完成，不再重下几十 MB。
      const playlistKey: string = HlsDownloader.playlistKey(playlist);
      // r585：旧格式指纹（r585 前落库、含签名 Query）迁移判定——总数一致
      // 即按同清单接受续传，存值随即在下方升级为 v2；避免存量任务一升级
      // 全整任务重下。v2 指纹比对已剥离签名，过期重抓只换 Query 不误判。
      const samePlaylist: boolean = task.hlsDoneSegments <= 0 ||
        task.hlsPlaylistKey === playlistKey;
      if (!samePlaylist && task.hlsDoneSegments > 0 &&
        (task.hlsPlaylistKey.length === 0 ||
          HlsDownloader.isLegacyPlaylistKey(task.hlsPlaylistKey, segments.length))) {
        logWarn(`清单指纹缺失/为旧格式，不认可续传，已完成 ${task.hlsDoneSegments} 片，整任务重下`);
      } else if (samePlaylist && task.hlsDoneSegments > 0 &&
        task.hlsPlaylistKey === playlistKey) {
        logInfo(`清单指纹一致（已剥离签名 Query），采用新签名续传，已完成 ${task.hlsDoneSegments} 片保留`);
      }
      // r550：定续传点之前先做计数-文件一致性校验——落盘计数可能是冒进
      // 值（暂存模式下缺口后的片也计入），校验按写盘真相纠正落盘字段，
      // 下面的续传计算（含 alreadyDone 判定）只吃纠正后的值，杜绝跳过
      // 未写盘分片的假完成
      await this.validateResumeTruth(task, segments, playlistKey, samePlaylist);
      let resumeFrom: number = 0;
      let existingSize: number = 0;
      let alreadyDone: boolean = false;
      if (task.hlsDoneSegments > 0 && samePlaylist) {
        let st: fs.Stat | null = null;
        try {
          st = fs.statSync(task.filePath);
        } catch (e) {
          let accessErr: string = '';
          try {
            fs.accessSync(task.filePath);
          } catch (e2) {
            accessErr = HlsDownloader.errorText(e2);
          }
          if (accessErr.length > 0) {
            // 文件确实不在：从头来（计数在下方清零）
            logWarn(`HLS 续传：文件不存在（stat: ${HlsDownloader.errorText(e)}；access: ${accessErr}），整任务重下`);
          } else {
            throw new Error(`HLS 续传状态读取失败：文件仍存在，stat 失败: ${HlsDownloader.errorText(e)}`);
          }
        }
        if (st !== null && st.size > 0) {
          if (task.hlsDoneSegments === segments.length) {
            if (task.hlsBytesDone > 0 && task.hlsBytesDone <= st.size) {
              if (st.size > task.hlsBytesDone) {
                try {
                  fs.truncateSync(task.filePath, task.hlsBytesDone);
                } catch (e) {
                  throw new Error(`HLS 续传截断失败：完成计数对账截到 ${task.hlsBytesDone} B，${HlsDownloader.errorText(e)}`);
                }
                logWarn(`HLS 已完成计数对账：截掉文件末尾未提交尾巴 ${st.size - task.hlsBytesDone} B`);
              }
              alreadyDone = true;
              existingSize = task.hlsBytesDone;
            } else {
              logWarn(`HLS 完成计数不可信：已完成 ${task.hlsDoneSegments} 片但字节 ${task.hlsBytesDone} B 与文件 ${st.size} B 不符，整任务重下`);
              task.hlsDoneSegments = 0;
              task.hlsBytesDone = 0;
            }
          } else if (task.hlsDoneSegments < segments.length &&
            task.hlsBytesDone > 0 && task.hlsBytesDone <= st.size) {
            if (task.hlsBytesDone < st.size) {
              try {
                fs.truncateSync(task.filePath, task.hlsBytesDone);
              } catch (e) {
                throw new Error(`HLS 续传截断失败：清理半截分片截到 ${task.hlsBytesDone} B，${HlsDownloader.errorText(e)}`);
              }
              logWarn(`HLS 续传：清掉文件末尾半截分片，截到 ${task.hlsBytesDone} B（原 ${st.size} B）`);
            }
            resumeFrom = task.hlsDoneSegments;
            existingSize = task.hlsBytesDone;
          } else {
            logWarn(`HLS 续传计数不可信：已完成 ${task.hlsDoneSegments} 片/${task.hlsBytesDone} B 与文件 ${st.size} B 不符，整任务重下`);
            task.hlsDoneSegments = 0;
            task.hlsBytesDone = 0;
          }
        }
      }
      if (alreadyDone) {
        // 分片已全部落盘，只是没走到收尾（被杀/断电）：按文件大小直接算完成
        task.downloadedSize = existingSize;
        task.totalSize = existingSize;
        task.hlsDoneSegments = segments.length;
        task.hlsBytesDone = existingSize;
        await store.updateTask(task);
        logInfo(`HLS 分片已全部落盘（${existingSize} B），跳过下载直接收尾`);
        // r614：视频已落盘但音轨可能还没合并（上轮在合并段被杀/失败）——
        // 收尾前先补音轨合并；暂停则本轮静默退出、续传再合。
        const mergedEarly: boolean = await this.downloadAudioAndMerge(task, hooks);
        if (!mergedEarly) {
          this.endPassive(task.id);
          exitRound();
          return;
        }
        this.endPassive(task.id);
        exitRound();
        return;
      }
      if (task.hlsDoneSegments > 0 && !samePlaylist) {
        logWarn('HLS 清单内容已变化（指纹不符），放弃续传、整任务重下');
      }
      if (resumeFrom > 0) {
        task.downloadedSize = existingSize;
        logInfo(`HLS 断点续传：跳过已下 ${resumeFrom}/${segments.length} 个分片，文件已有 ${existingSize} B`);
      } else {
        // 从头写：进度归零 + 截断，保证“文件内容”和“进度”始终一致
        task.downloadedSize = 0;
        task.hlsDoneSegments = 0;
        task.hlsBytesDone = 0;
        try {
          fs.truncateSync(task.filePath, 0);
        } catch (e) {
          // 文件还不存在，下面 open 时创建
        }
      }
      if (task.hlsPlaylistKey !== playlistKey) {
        task.hlsPlaylistKey = playlistKey;
        await store.updateTask(task);
      }
      this.segmentProgress.set(task.id, { done: resumeFrom, total: segments.length });
      // r542：显示回写用的已到手集合以续传已写分片播种（0..resumeFrom-1
      // 均已落盘、当然算到手），本轮新到手的片在此之上累加（见
      // noteDisplaySegment）
      const arrivedSeed: Set<number> = new Set<number>();
      for (let s: number = 0; s < resumeFrom; s++) {
        arrivedSeed.add(s);
      }
      this.displayArrived.set(task.id, arrivedSeed);
      // r554：解密失败计数按轮清零——每轮（含自动重试/手动续传）重新
      // 给 3 次预算，轮内靠补抓/冲刷的多次解密尝试累计（见 writeOneBuf）
      this.decryptFailCounts.delete(task.id);
      // r543：挂起/暂存跨轮对账（同进程内上一轮暂停/中断留下的状态）：
      // 整任务重下（resumeFrom=0，含清单指纹不符）时残留全部作废（暂存
      // 字节是旧清单内容，绝不能混进新文件）；续传时清掉已写盘序号
      // （< resumeFrom）的残留条目，剩下的挂起集/暂存集由本轮接管
      if (resumeFrom === 0) {
        this.clearParkedStateById(task.id);
        // r550：整任务重下时旧写盘真相一并作废（文件随即截断重写，
        // 第一片落盘时真相会按新内容重建）
        this.deleteWriteTruth(task);
      } else {
        const staleParked: Set<number> | undefined = this.parkedSegs.get(task.id);
        if (staleParked) {
          const dropP: number[] = [];
          staleParked.forEach((idx: number): void => {
            if (idx < resumeFrom) {
              dropP.push(idx);
            }
          });
          for (const idx of dropP) {
            staleParked.delete(idx);
          }
          if (staleParked.size === 0) {
            this.parkedSegs.delete(task.id);
          }
        }
        const staleSpool: Map<number, string> | undefined = this.spoolSegs.get(task.id);
        if (staleSpool) {
          const dropS: number[] = [];
          staleSpool.forEach((path: string, idx: number): void => {
            if (idx < resumeFrom) {
              dropS.push(idx);
            }
          });
          for (const idx of dropS) {
            const p: string | undefined = staleSpool.get(idx);
            staleSpool.delete(idx);
            if (p) {
              try {
                fs.unlinkSync(p);
              } catch (e) {
                // 暂存文件删不掉不阻塞
              }
            }
          }
          if (staleSpool.size === 0) {
            this.spoolSegs.delete(task.id);
          }
        }
      }
      // r392（用户授权的定点例外）：分片总数落库——内存进度表重启即失，
      // 进度条/分块图靠它兜底（已下 ÷ 总数），暂停态重启后不再显示空条
      if (task.hlsTotalSegments !== segments.length) {
        task.hlsTotalSegments = segments.length;
        await store.updateTask(task);
      }
      const file: fs.File = fs.openSync(task.filePath,
        resumeFrom > 0
          ? (fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.APPEND)
          : (fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC));
      const fd: number = file.fd;
      // 真实已落盘字节（= 续传起点 + 本次写入量），落库和截断都以它为准
      let written: number = existingSize;
      // 续传用 APPEND 模式：写自动追加到文件末尾，不会从头覆盖已下的内容。
      // fMP4：先把初始化分片（#EXT-X-MAP）写到文件头，再写媒体分片，拼出来才是能播的 MP4。
      // 续传时初始化分片已在文件里，不重写。
      if (playlist.initUri.length > 0 && resumeFrom === 0) {
        let initBuf: ArrayBuffer;
        try {
          initBuf = await this.fetchInitSegment(playlist.initUri,
            playlist.initByteRange, task);
          writeFully(fd, initBuf);
        } catch (e) {
          try {
            fs.closeSync(fd);
          } catch (e2) {
            // 关失败不掩盖原错误
          }
          throw e as Error;
        }
        written += initBuf.byteLength;
        // r550：初始化分片的字节也进写盘真相（writtenBytes 含它、
        // writtenSegments 只数媒体分片，与 hlsBytesDone 口径一致）
        this.persistWriteTruth(task, 0, written, playlistKey);
        logInfo(`fMP4 初始化分片已写入: ${initBuf.byteLength} B`);
      }
      const slow: boolean = this.slowTasks.has(task.id);
      const batchSize: number = slow ? 1 : HlsDownloader.concurrency();
      // r473：会话等待按轮聚合——桥的 downloadBatch 每批各报一次等待/进度，
      // 直接透传会让卡面在「下载中/等待中」之间逐批闪烁。本轮第一次出现
      // 等待才上报 true、第一次出数据（桥报 false 或任何字节进度）即上报
      // false 并封口，后续批的等待不再上报。
      const sessionWaitAgg: SessionWaitAgg = { shown: false, sealed: false };
      const sessionWaitCb = (waiting: boolean): void => {
        if (waiting) {
          if (!sessionWaitAgg.shown && !sessionWaitAgg.sealed) {
            sessionWaitAgg.shown = true;
            if (hooks.onSessionWait) {
              hooks.onSessionWait(task, true);
            }
          }
        } else if (sessionWaitAgg.shown && !sessionWaitAgg.sealed) {
          sessionWaitAgg.sealed = true;
          if (hooks.onSessionWait) {
            hooks.onSessionWait(task, false);
          }
        }
      };
      // r154：每轮最多刷新 2 次清单，避免 CDN 一直 403 时无限重拉
      let refreshCount: number = 0;
      try {
        let done = resumeFrom;
        // r543：暂存模式（见 parkSegment / spoolBuf）：已有挂起片或暂存
        // 片（本轮刚产生、或上一轮同进程残留被接管）时为 true——拉到
        // 的片先落暂存文件、由 flushSpool 按序写盘，缺口（挂起片）补
        // 齐前成品文件不留洞；缺口与暂存都清零后退出、恢复直写口径
        let spoolMode: boolean = (this.parkedSegs.get(task.id)?.size ?? 0) > 0 ||
          (this.spoolSegs.get(task.id)?.size ?? 0) > 0;
        // r543：写一片的统一口径（与原写盘循环逐字同义：解密 → 写盘 →
        // 计数 → r542 显示记账 → 进度回调 → 落库）。afterWrite 在
        // 「计数已更新、显示记账未更新」的那一点回调——普通写盘路径
        // 在那里做 r385 的 downloadedSize 重锚（written + unwritten），
        // 暂存冲刷路径不传（暂存片字节在拉取期已由各路线计入
        // downloadedSize，冲刷只落盘、不重锚）。写盘即脱挂：挂起过的
        // 片经任何路径写下后从挂起集移除
        const writeOneBuf = async (seg: HlsSegment, rawBuf: ArrayBuffer,
          afterWrite?: () => void): Promise<void> => {
          // r550：顺序守卫——本函数是目标文件的唯一写点，done 就是文件
          // 的严格前缀。序号不等于当前写盘点的分片绝不许直写：写下去
          // 内容会落到错误位置、计数却照涨，正是「计数冒进、续传假完
          // 成」的成因。乱序片改落暂存（与各暂存分支同口径：字节留在
          // downloadedSize 的未写账里、不调 afterWrite），由 flushSpool
          // 按序冲刷；守卫命中即打日志留痕，供日后定位是哪条供片路径
          // 在写盘点之外送片。flushSpool 调用恒满足 seg.index === done
          // （按 segments[done] 取片），不会命中本守卫。
          if (seg.index !== done) {
            logWarn(`写盘顺序异常：分片 ${seg.index} 在写盘点 ${done} 被要求直写，已改落暂存待按序冲刷（直写会污染文件与计数）`);
            this.spoolBuf(task, seg, rawBuf);
            spoolMode = true;
            return;
          }
          let data: Uint8Array = new Uint8Array(rawBuf);
          // r596 Phase3：SAMPLE-AES TS 解密靠首字节 0x47 分流，伪装头
          // 在密文外时须解密前先剥（仅 TS 路径：无 EXT-X-MAP）
          if (playlist.initUri.length === 0 && seg.keyMethod.startsWith('SAMPLE-AES')) {
            const pre: TsStripResult = stripTsDisguiseHeader(data);
            if (pre.stripped > 0) {
              logInfo(`TS 伪装头剥离：分片 ${seg.index} 解密前裁掉 ${pre.stripped} B`);
              data = pre.data;
            }
          }
          if (seg.keyUri.length > 0) {
            // r554：解密失败只降级单片——旧口径解密一抛错整轮判死（某批
            // 4/4 结算后写盘解密环节整轮失败、自动重试整轮重来，
            // 2026-12-10 13:05 实测 21 次/4 任务，均为某次供片正文坏了
            // ——密文字节数非 16 整数倍，重试换路重拉即好）。新口径：
            // 解密抛错时该片按「未到手」处理——不写盘、不推进写盘点、
            // 不动暂存与真相账，转入挂起集走既有补抓链重拉（重拉回来
            // 解密通过即按序续写，后续片由顺序守卫自动转暂存，不留
            // 洞）。每次失败打定责行（来源路线由 segBodySource 记、
            // 字节数与 mod16 供判读）。防死循环：同片本轮累计 3 次仍
            // 失败才升级——抛原解密错误整轮失败：密钥整体错误时第一
            // 片就会连炸到上限、以明确错误及时终结，不无限重拉、也不
            // 把整表轮一遍。注：本 catch 覆盖解密调用整体（含首次取密
            // 钥）——密钥取回后即缓存，稳态失败都是 cipher 类；取钥失
            // 败同受 3 次上限约束、终局错误原文不变。
            try {
              if (seg.keyMethod.startsWith('SAMPLE-AES')) {
                data = await this.decryptSampleAes(data, seg, task);
              } else {
                data = await this.decryptSegment(data, seg, task);
              }
            } catch (decErr) {
              const err: Error = decErr instanceof Error ? decErr : new Error(`${decErr}`);
              let cntMap: Map<number, number> | undefined = this.decryptFailCounts.get(task.id);
              if (!cntMap) {
                cntMap = new Map<number, number>();
                this.decryptFailCounts.set(task.id, cntMap);
              }
              const cnt: number = (cntMap.get(seg.index) ?? 0) + 1;
              cntMap.set(seg.index, cnt);
              const src: string = this.segBodySource.get(task.id)?.get(seg.index) ?? '未知';
              logWarn(`解密失败：任务 ${task.id} 分片 ${seg.index} 来源=${src}，正文 ${rawBuf.byteLength} 字节（mod16=${rawBuf.byteLength % 16}），本轮累计第 ${cnt} 次，错误=${err.message}——该片降级重拉`);
              if (cnt >= 3) {
                throw err;
              }
              let pkSet2: Set<number> | undefined = this.parkedSegs.get(task.id);
              if (!pkSet2) {
                pkSet2 = new Set<number>();
                this.parkedSegs.set(task.id, pkSet2);
              }
              pkSet2.add(seg.index);
              this.parkedErrors.set(task.id, err);
              spoolMode = true;
              return;
            }
            // 解密通过：该片的历史失败计数清零（坏片换路重拉成功后
            // 不再背着旧账，后续真出问题重新累计）
            this.decryptFailCounts.get(task.id)?.delete(seg.index);
          }
          // r596 Phase3：TS 伪装头剥离（落盘/合并单写点，续传真相账
          // 按剥后字节记、与文件实际一致；暂存片冲刷同经此点。
          // fMP4 路径 initUri 非空不剥，加密片解密后剥）
          if (playlist.initUri.length === 0) {
            const strip: TsStripResult = stripTsDisguiseHeader(data);
            if (strip.stripped > 0) {
              logInfo(`TS 伪装头剥离：分片 ${seg.index} 裁掉 ${strip.stripped} B 伪装头`);
              data = strip.data;
            }
          }
          writeFully(fd, data.buffer.slice(data.byteOffset, data.byteOffset + data.byteLength));
          written += data.byteLength;
          done++;
          task.hlsDoneSegments = done;
          task.hlsBytesDone = written;
          if (afterWrite) {
            afterWrite();
          }
          const dispProg: SegmentProgress | undefined = this.segmentProgress.get(task.id);
          const dispDone: number = dispProg ? Math.max(done, dispProg.done) : done;
          this.segmentProgress.set(task.id, { done: dispDone, total: segments.length });
          const pkSet: Set<number> | undefined = this.parkedSegs.get(task.id);
          if (pkSet && pkSet.has(seg.index)) {
            pkSet.delete(seg.index);
            if (pkSet.size === 0) {
              this.parkedSegs.delete(task.id);
            }
          }
          hooks.onProgress(task, done, segments.length);
          await store.updateHlsProgress(task.id, done, written);
          // r550：写盘真相与落盘计数同点落盘（顺序守卫保证 done/written
          // 此刻就是严格前缀真相）；续传校验靠它对账，见
          // validateResumeTruth
          this.persistWriteTruth(task, done, written, task.hlsPlaylistKey);
        };
        // r543：暂存冲刷——从 done 起逐片把已暂存的分片按序写盘，写到
        // 第一个缺口（未拉到/挂起中）为止。暂存文件读不出来（被外部
        // 清掉等）不硬失败：该片转入挂起集等补抓，冲刷就此停住
        const flushSpool = async (): Promise<void> => {
          const spoolMap: Map<number, string> | undefined = this.spoolSegs.get(task.id);
          if (!spoolMap) {
            return;
          }
          while (done < segments.length) {
            const seg: HlsSegment = segments[done];
            const path: string | undefined = spoolMap.get(seg.index);
            if (!path) {
              break;
            }
            let buf: ArrayBuffer;
            try {
              buf = HlsDownloader.readSpoolBuf(path);
            } catch (e) {
              spoolMap.delete(seg.index);
              let pk2: Set<number> | undefined = this.parkedSegs.get(task.id);
              if (!pk2) {
                pk2 = new Set<number>();
                this.parkedSegs.set(task.id, pk2);
              }
              pk2.add(seg.index);
              this.parkedErrors.set(task.id, HttpClient.normalizeError(e as Object));
              logWarn(`分片 ${seg.index} 暂存文件读取失败（${(e as Error).message}），转入挂起待补`);
              break;
            }
            spoolMap.delete(seg.index);
            try {
              fs.unlinkSync(path);
            } catch (e2) {
              // 暂存文件删不掉不阻塞
            }
            await writeOneBuf(seg, buf);
          }
          if (spoolMap.size === 0) {
            this.spoolSegs.delete(task.id);
          }
        };
        // r553：本函数自此是补抓异步泵的「一轮」函数体（见下方
        // kickRefillPump 注），只抓取落暂存、绝不写盘。
        // r543：补抓一轮挂起片（补到先暂存、由 flushSpool 按序写盘）。
        // 返回本轮补到的片数与「有没有真正发出抓取」；补不到的留在挂
        // 起集（错误记 parkedErrors），不在本轮内重试。
        // r544：补抓改走 fetchParkedSegment 的常驻宿主链（旁听 → 宿主
        // CDP → 宿主 fetch）——r543 走的浏览器页链在用户停在非浏览器
        // 页时全级未就绪秒败（见 fetchParkedSegment 注）。realAttempt
        // 供等待段安全阀判读：全轮未就绪秒败不算零进展。
        const fillParkedOnce = async (): Promise<ParkedFillResult> => {
          const refillRunKey: string = this.runKeys.get(task.id) ?? '';
          const refillStale = (): boolean => {
            return (this.runKeys.get(task.id) ?? '') !== refillRunKey ||
              this.cancelFlags.has(task.id) || this.pauseFlags.has(task.id) ||
              !refillRoundAlive;
          };
          const pk: Set<number> | undefined = this.parkedSegs.get(task.id);
          if (!pk || pk.size === 0) {
            return { filled: 0, realAttempt: false };
          }
          const indices: number[] = [];
          pk.forEach((idx: number): void => {
            indices.push(idx);
          });
          indices.sort((a: number, b: number): number => a - b);
          // r555：补抓路线按任务资格分流——未打标/非 hostGate 的普通
          // 任务先走经典链（fetchSegment 全级：Aria2→原生→会话头→浏
          // 览器各级当场兜底），回前台后不依赖来源页能打开、当场直
          // 通补齐；经典链全灭才落宿主补抓链。已打标/hostGate 任务
          // （真门控）维持 r544 宿主链原样：它们的普通路线已被实证
          // 全灭，直通先行只是白撞。分流判据只看本轮起步时的资格，
          // 轮内某片真挣到标后 fetchSegment 自会按已打标口径走。
          const straightFirst: boolean = !this.browserOnlyTasks.has(task.id) &&
            !this.hostGateTasks.has(task.id);
          logInfo(`挂起补片：开始补抓任务 ${task.id} 的 ${indices.length} 片挂起分片（${straightFirst ? '经典链直通优先，失败再走常驻宿主路径' : '经常驻宿主路径：旁听 → 宿主 CDP → 宿主 fetch'}）`);
          let filled: number = 0;
          let realAttempt: boolean = false;
          for (const idx of indices) {
            if (refillStale()) {
              break;
            }
            if (idx < 0 || idx >= segments.length) {
              pk.delete(idx);
              continue;
            }
            const seg: HlsSegment = segments[idx];
            // r605：真抓前先查池——挂起后旁听扫掠/迟到收口可能已把本
            // 片抄进池/暂存，命中直接落暂存摘挂起，不再真抓（旧口径
            // 靠补片链一级旁听 4~5ms 秒抄空转一轮，还把日志读成
            // 「补抓成功」掩盖误挂起）。不计 realAttempt：没发出抓取。
            const pooledBuf: ArrayBuffer | null = this.consumePooledSegment(task, seg,
              (): void => {
                hooks.onProgress(task, done, segments.length);
              });
            if (pooledBuf !== null) {
              if (refillStale()) {
                break;
              }
              this.noteDisplaySegment(task, seg.index);
              this.spoolBuf(task, seg, pooledBuf);
              pk.delete(idx);
              filled++;
              hooks.onProgress(task, done, segments.length);
              continue;
            }
            // r555：直通段是否真发出过抓取（宿主段记账在 fetchParked-
            // Segment 侧，失败收口时两段合并判 realAttempt）
            let segRealAttempt: boolean = false;
            try {
              let buf: ArrayBuffer;
              if (straightFirst) {
                try {
                  buf = await this.fetchSegment(task, seg,
                    (): void => {
                      hooks.onProgress(task, done, segments.length);
                    });
                  segRealAttempt = true;
                  logInfo(`挂起补片：分片 ${seg.index} 经经典链直通补到（${buf.byteLength} 字节）`);
                } catch (straightErr) {
                  const sErr: Error = straightErr instanceof Error ? straightErr : new Error(`${straightErr}`);
                  if (!HlsDownloader.isNotReadyError(sErr) &&
                    !HlsDownloader.isParkClassError(sErr)) {
                    segRealAttempt = true;
                  }
                  logWarn(`挂起补片：分片 ${seg.index} 经典链直通补抓失败（${sErr.message}），改走宿主补抓链`);
                  buf = await this.fetchParkedSegment(task, seg,
                    (): void => {
                      hooks.onProgress(task, done, segments.length);
                    });
                }
              } else {
                buf = await this.fetchParkedSegment(task, seg,
                  (): void => {
                    hooks.onProgress(task, done, segments.length);
                  });
              }
              realAttempt = true;
              if (refillStale()) {
                break;
              }
              this.noteDisplaySegment(task, seg.index);
              this.spoolBuf(task, seg, buf);
              pk.delete(idx);
              filled++;
              // 补到一片即报进度：到手集已涨，通知/卡片当场跟上，
              // 不等下一批结算（写盘点仍由 flushSpool 按序推进）。
              hooks.onProgress(task, done, segments.length);
            } catch (e) {
              if (refillStale()) {
                break;
              }
              const err: Error = HttpClient.normalizeError(e as Object);
              this.parkedErrors.set(task.id, err);
              // r549：本片一级旁听死于内部文件类错误时不算真尝试（与
              // r544 未就绪同理：抓取链被内部状态误杀，不许烧尾段安全
              // 阀把只差一片的任务误判 FAILED）。
              // r555：直通段真发出过抓取时同算真尝试（两段记账合并）。
              if (segRealAttempt ||
                (!HlsDownloader.isNotReadyError(err) &&
                  !this.parkedInternalRounds.has(task.id))) {
                realAttempt = true;
              }
            }
          }
          if (pk.size === 0) {
            this.parkedSegs.delete(task.id);
            logInfo(`挂起补片：任务 ${task.id} 挂起分片已全部补到`);
          } else if (filled === 0 && !realAttempt) {
            logInfo(`挂起补片：本轮未就绪、未发出抓取，任务 ${task.id} 还剩 ${pk.size} 片挂起（不计补抓无进展）`);
          } else {
            logInfo(`挂起补片：本轮补到 ${filled} 片，任务 ${task.id} 还剩 ${pk.size} 片挂起`);
          }
          return { filled: filled, realAttempt: realAttempt };
        };
        // r553：补抓异步泵——fillParkedOnce 自此只是泵的「一轮」函数体，
        // 不再被主循环同步 await。旧结构里批头同步等补抓：一级旁听的
        // 长等待（等会话扫掠/等片）整段堵住主批次，其间后续批次既不
        // 拉取也不结算（2026-12-10 11:30:53–11:32:45 实证：补 1069
        // 一次旁听等待堵 111 秒，接管速率从约 65 片/分塌到约 8 片/分）。
        // 并发结构：泵与主批次同在一条 JS 线程上、只在 await 点交错——
        // 泵只做「抓取 → spoolBuf 落暂存 → 摘挂起集」，绝不碰写盘；
        // 写盘（writeOneBuf/flushSpool、done/written 计数）仍只由主
        // 循环在批头/批尾的冲刷点按序推进。spoolBuf 是全同步函数（开
        // 文件→整片写→关→登记映射，无 await），泵的落片对冲刷方而
        // 言是原子到达，不存在读到半截暂存文件的窗口；写盘顺序不
        // 变量（成品文件 = 分片严格前缀）由 flushSpool 只按
        // segments[done] 取片 + writeOneBuf 的 r550 顺序守卫继续守。
        // 泵的轮次纪律与旧同步口径一致：同一时刻至多一轮在跑（踢重复
        // 是 no-op）；起轮门 = 本轮存活 + 有挂起片 +（应用在前台 或
        // r556 宿主后台在场探针新鲜阳性）——r556 前是「前台」单条件
        // （后台不补抓）；r561 承载改回根层后，后台探针在场即
        // 证明补抓链的宿主三级可用，后台照常起轮，真死时各级回的仍
        // 是未就绪类错误、不烧尾段安全阀（r544 口径不变）；每轮结果
        // 至多留一份最近值供尾段阀门记账消费（waitRefillPass 取走即
        // 清，不重复计轮）。
        // 在途轮次跨轮残留的上界：一轮开始后若本轮已收口（暂停/完成
        // 出口），该轮仍是有界单轮（fillParkedOnce 逐片查暂停/取消
        // 标志），落的片走暂存供续传复用，不写成品文件、无副作用。
        let refillPassRunning: boolean = false;
        let refillLatest: ParkedFillResult | null = null;
        const refillWaiters: Array<(r: ParkedFillResult) => void> = [];
        // 补片冷却：真尝试零补到后，批头/批尾的例行踢泵不再立刻重开
        // 一轮（2026-12-14 真机每批一轮、会话/AVSession/探针反复重建）。
        // 冷却 15 秒起、连续零补到翻倍、上限 60 秒，补到片即清。
        // 尾段 waitRefillPass 是安全阀记账的正式轮次，force 绕过冷却，
        // 阀门口径（6 轮真尝试）不变；冷却只压主循环期的机会主义踢泵。
        let refillCooldownUntil: number = 0;
        let refillZeroStreak: number = 0;
        const kickRefillPump = (force: boolean = false): void => {
          if (refillPassRunning || !refillRoundAlive) {
            return;
          }
          if (!force && Date.now() < refillCooldownUntil) {
            return;
          }
          if ((this.parkedSegs.get(task.id)?.size ?? 0) === 0) {
            return;
          }
          if (!WebViewFetcher.isAppForeground() && !SniffHost.isBackgroundAlive()) {
            return;
          }
          refillPassRunning = true;
          (async (): Promise<void> => {
            let res: ParkedFillResult = { filled: 0, realAttempt: false };
            try {
              res = await fillParkedOnce();
            } catch (e) {
              logWarn(`挂起补片：任务 ${task.id} 整轮补抓异常（${HlsDownloader.errorText(e)}），按真尝试零进展计`);
              res = { filled: 0, realAttempt: true };
            }
            refillPassRunning = false;
            if (res.filled > 0) {
              refillZeroStreak = 0;
              refillCooldownUntil = 0;
            } else if (res.realAttempt) {
              refillZeroStreak++;
              const cooldownMs: number = Math.min(60000,
                15000 * Math.pow(2, refillZeroStreak - 1));
              refillCooldownUntil = Date.now() + cooldownMs;
              logInfo(`挂起补片冷却：任务 ${task.id} 本轮真尝试零补到（连续 ${refillZeroStreak} 轮），` +
                `主循环踢泵冷却 ${Math.round(cooldownMs / 1000)} 秒再试（尾段正式轮次不受冷却影响）`);
            }
            const w: ((r: ParkedFillResult) => void) | undefined = refillWaiters.shift();
            if (w) {
              w(res);
            } else {
              refillLatest = res;
            }
          })();
        };
        // 尾段阀门记账用：取最近一轮补抓结果（有等待者队列时结果直达
        // 等待者、不经 refillLatest）；没有现成结果且无轮在跑时现起
        // 一轮并等它；起轮被门挡下（本轮收口/无挂起片）时回零进展
        // 结果，由尾段按原口径退避续等，不在此死等。
        const waitRefillPass = async (): Promise<ParkedFillResult> => {
          if (refillLatest !== null) {
            const r: ParkedFillResult = refillLatest;
            refillLatest = null;
            return r;
          }
          kickRefillPump(true);
          if (!refillPassRunning) {
            return { filled: 0, realAttempt: false };
          }
          return new Promise<ParkedFillResult>((resolve: (r: ParkedFillResult) => void): void => {
            refillWaiters.push(resolve);
          });
        };
        // r543：缺口已补齐且暂存已冲净时退出暂存模式——此时 done 已
        // 追平已拉批界（暂存模式下 done 只由 flushSpool 推进），后续
        // 批次恢复直写口径
        const maybeExitSpool = (): void => {
          if (spoolMode &&
            (this.parkedSegs.get(task.id)?.size ?? 0) === 0 &&
            (this.spoolSegs.get(task.id)?.size ?? 0) === 0) {
            spoolMode = false;
          }
        };
        // r562：批长可变（接管期放大，见 TAKEOVER_BATCH 注）——循环改
        // while 手工推进：正常批尾 i += batch.length，暂存整批已就绪
        // 的 continue 同样推进，清单刷新重试的 continue 不推进（原地
        // 重切本批）。其余语义与原 for 逐项一致。
        let i: number = resumeFrom;
        while (i < segments.length) {
          if (this.cancelFlags.has(task.id) || this.pauseFlags.has(task.id)) {
            // 暂停/取消：保持已经写下去的字节。进度对齐到“真实落盘字节”——
            // 预取但还没写下去的段不算，否则列表里的体积比文件大，续传时又对不上。
            task.downloadedSize = written;
            this.endPassive(task.id);
            exitRound();
            return;
          }
          // r562/r563：接管状态在册时批长放大（滑动窗口，工人游标
          // 取片）；按已接管片均字节折算、批内缓冲不超字节上限。
          // 非接管批（含接管点火批本身，状态在 fetchBatchSettled 内
          // 才建）批长与原口径一致。
          let batchLen: number = batchSize;
          const tkState: TakeoverState | undefined = this.takeoverStates.get(task.id);
          // r615：普通任务滑动窗口预取（见 PLAIN_WINDOW_MULT 注）——
          // 门禁隔离：已打标/host 标记/复核中/接管中/慢速一律不放大；
          // 批中途被打标的任务本批兜底池已封顶（fetchBatchSettled），
          // 下一批起自动回受控批长
          if (!slow && !tkState && done > 0 &&
            !this.browserOnlyTasks.has(task.id) &&
            !this.hostGateTasks.has(task.id) &&
            !this.restoredMarkTasks.has(task.id)) {
            batchLen = batchSize * PLAIN_WINDOW_MULT;
            const avgBytes: number = written / done;
            if (avgBytes > 0) {
              const byBytes: number = Math.floor(PLAIN_WINDOW_BYTES / avgBytes);
              if (byBytes < batchLen) {
                batchLen = Math.max(batchSize, byBytes);
              }
            }
          }
          if (!slow && tkState) {
            // r565：批长随自适应并发走（4 倍工人，屏障频率与 r562
            // 同比）：并发 2→批 8、4→16、8→32（TAKEOVER_BATCH 封顶）。
            // 片均字节未明（接管刚点火、并发起始 4）时批长 16，防大片
            // 任务首批缓冲失控；均值有了再按 48MB 上限折算
            batchLen = Math.min(TAKEOVER_BATCH, tkState.concurrency * 4);
            if (tkState.done > 0 && tkState.bytesDone > 0) {
              const avgBytes: number = tkState.bytesDone / tkState.done;
              const byBytes: number = Math.floor(TAKEOVER_BATCH_BYTES / avgBytes);
              if (byBytes < batchLen) {
                batchLen = Math.max(batchSize, byBytes);
              }
            }
          }
          const batch: HlsSegment[] = segments.slice(i, i + batchLen);
          // r543：暂存模式下本批若已全部暂存/写盘（上一轮或本轮前段拉
          // 到的）——不再重复拉取：先补挂起缺口（在前台时）、冲刷，
          // 整批处理完直接进下一批
          if (spoolMode) {
            // r553：批头只踢补抓泵一脚（泵与主批次并行抓取、落暂存），
            // 不再同步等补抓完才走本批；冲刷照旧在批头做——泵已落的
            // 片当场按序写掉，未落的等批尾/下一批批头再冲（见
            // kickRefillPump 注）。
            kickRefillPump();
            await flushSpool();
            maybeExitSpool();
            // 注：判定不许套在 spoolMode 里——刚退出暂存模式恰恰说明本
            // 批已全部写盘，此时落进 fetchBatchSettled 会整批重拉重写
            let allSpoolReady: boolean = true;
            for (const s of batch) {
              if (s.index >= done && !(this.spoolSegs.get(task.id)?.has(s.index))) {
                allSpoolReady = false;
                break;
              }
            }
            if (allSpoolReady) {
              i += batch.length;
              continue;
            }
          }
          let bufs: ArrayBuffer[] = [];
          // r456：本批写盘后是否按暂停/取消收尾（见下面逐片结算的说明）
          let stopAfterBatch: boolean = false;
          // r543：本批已拉到的总字节（写盘前缀 + 转暂存的部分都算），作
          // r385 unwritten 的初值——无挂起时与「bufs 字节和」逐字等价
          let batchFetchedBytes: number = 0;
          try {
            // r456：逐片结算，不再 Promise.all 一损俱损。暂停的 native 取消会让
            // 本批在途 Aria2 分片立刻报错；整批等齐后看第一处失败：
            // - 是暂停/取消（标志已置，或错误本身就是取消）：失败点之前的成功
            //   前缀照常走下面的写盘流程（已下的不白下），缺口及之后的分片不写、
            //   续传时按 hlsDoneSegments 重下，文件不会留洞；
            // - 不是（真实失败）：抛第一处错误，走下面 catch 的既有逻辑
            //   （stale-url 刷清单重试 / 失败收尾），与旧版行为逐字一致。
            // 非 Aria2 兜底路线的在途分片不受 native 取消影响，按自身结果结算：
            // 成功且在失败点之前就进前缀，仍在跑的会等它自己结束才结算本批。
            const settledBufs: (ArrayBuffer | null)[] = [];
            const settledErrs: (Error | null)[] = [];
            for (let k = 0; k < batch.length; k++) {
              settledBufs.push(null);
              settledErrs.push(null);
            }
            // r463：整批改走 fetchBatchSettled（Aria2 单会话批量下载 + 逐片
            // 结算），结算口径与此前逐片 Promise.all 调 fetchSegment 完全一致：
            // 成功前缀、第一处失败、暂停/取消的“停止”判定都在下面原样走。
            await this.fetchBatchSettled(task, batch, settledBufs, settledErrs,
              () => hooks.onProgress(task, done, segments.length), sessionWaitCb,
              segments.length - i);
            // r543：本批被转挂起的批内下标（fetchBatchSettled 内的
            // convertParkedErrors 记的）读后即清；parkPos 是缺口位置——
            // 写盘前缀不许跨过它（缺口处缓冲为 null）
            const parkedLocal: Set<number> = this.batchParked.get(task.id) ?? new Set<number>();
            this.batchParked.delete(task.id);
            let parkPos: number = -1;
            parkedLocal.forEach((p: number): void => {
              if (parkPos < 0 || p < parkPos) {
                parkPos = p;
              }
            });
            let failIdx: number = -1;
            for (let k = 0; k < batch.length; k++) {
              if (settledErrs[k]) {
                failIdx = k;
                break;
              }
            }
            if (failIdx < 0) {
              if (!spoolMode && parkPos < 0) {
                bufs = settledBufs.map((b: ArrayBuffer | null): ArrayBuffer => b as ArrayBuffer);
              } else if (!spoolMode) {
                // r543：本批首次出现挂起——缺口之前的片照常写盘，缺口
                // 及其后已拉到的片转暂存，本轮自此进暂存模式
                bufs = settledBufs.slice(0, parkPos)
                  .map((b: ArrayBuffer | null): ArrayBuffer => b as ArrayBuffer);
                for (let k = parkPos; k < batch.length; k++) {
                  const sb: ArrayBuffer | null = settledBufs[k];
                  if (sb) {
                    this.spoolBuf(task, batch[k], sb);
                  }
                }
                spoolMode = true;
                logInfo(`分片挂起：任务 ${task.id} 进入暂存模式（缺口之后已拉到的分片先落暂存文件、按序写盘）`);
              } else {
                // r543：暂存模式——整批已拉到的片全转暂存，写盘交给批
                // 尾的 flushSpool 按序推进（缺口之前的存量先行）
                for (let k = 0; k < batch.length; k++) {
                  const sb: ArrayBuffer | null = settledBufs[k];
                  if (sb) {
                    this.spoolBuf(task, batch[k], sb);
                  }
                }
                bufs = [];
              }
            } else {
              const firstErr: Error = settledErrs[failIdx] as Error;
              const stopping: boolean = this.cancelFlags.has(task.id) ||
                this.pauseFlags.has(task.id) || HlsDownloader.isAria2Cancelled(firstErr);
              if (!stopping) {
                throw firstErr;
              }
              // r543：写盘前缀上限取失败点与挂起缺口的较小者；暂存模式
              // 下前缀不直写、转暂存后由 flushSpool 按序写（暂停收尾在
              // 冲刷后仍按 written 对齐，与旧口径一致）。缺口之后的分片
              // 与旧口径一样不留（续传重下）
              let limit: number = failIdx;
              if (parkPos >= 0 && parkPos < limit) {
                limit = parkPos;
              }
              if (spoolMode) {
                for (let k = 0; k < limit; k++) {
                  const sb: ArrayBuffer | null = settledBufs[k];
                  if (sb) {
                    this.spoolBuf(task, batch[k], sb);
                  }
                }
                bufs = [];
              } else {
                bufs = settledBufs.slice(0, limit)
                  .map((b: ArrayBuffer | null): ArrayBuffer => b as ArrayBuffer);
              }
              stopAfterBatch = true;
            }
            // r543：本批已拉到字节合计（r385 unwritten 初值，见上）
            for (const b of settledBufs) {
              if (b) {
                batchFetchedBytes += b.byteLength;
              }
            }
          } catch (e) {
            // r513：带嗅探正文的任务不重拉清单（正文为准）——按原错误失败，
            // 引擎自动重试会重新走 start()、继续用同一份正文。
            if (bodyTask) {
              logWarn(`HLS：分片拉取失败（${(e as Error).message}）；任务带嗅探清单正文，不重拉清单`);
              throw HttpClient.normalizeError(e as Object);
            }
            // r154：分片 403 可能是地址过期了（不是限速），重拉一次清单拿新地址再试。
            // r216：auth_key 过期后有些站不回 403、而是掐断连接（partial file），同样重拉清单。
            // 只有分片数一致（同一份内容）才换地址；重拉失败或次数用完就按原错误失败。
            if (!HlsDownloader.isStaleUrlError(e as Error) || refreshCount >= 2) {
              throw HttpClient.normalizeError(e as Object);
            }
            const refreshed = await this.refreshPlaylist(task);
            if (!refreshed || refreshed.playlist.segments.length !== segments.length) {
              if (refreshed) {
                logWarn(`HLS：新清单分片数变了（${segments.length} → ${refreshed.playlist.segments.length}），放弃刷新`);
              }
              throw HttpClient.normalizeError(e as Object);
            }
            // r585：指纹（剥离签名）一致才采用新清单——只换 Query 签名时
            // 新签名映射到未下载分片、已落盘分片保留；路径变了（换变体/
            // 换 CDN）不采用，防把另一条流拼到已写文件后
            const refreshedKey: string = HlsDownloader.playlistKey(refreshed.playlist);
            if (task.hlsPlaylistKey.length > 0 && refreshedKey !== task.hlsPlaylistKey &&
              !HlsDownloader.isLegacyPlaylistKey(task.hlsPlaylistKey, segments.length)) {
              logWarn('HLS：新清单指纹不符（分片路径已变化，非仅签名过期），放弃刷新');
              throw HttpClient.normalizeError(e as Object);
            }
            refreshCount++;
            segments = refreshed.playlist.segments;
            playlist = refreshed.playlist;
            playlistForFallback = refreshed.playlist;
            // r585：旁听分片表同步换新签名，防旁听按过期地址抄片
            this.playlistSegments.set(task.id, segments);
            this.sampleAesInitByTask.set(task.id,
              playlist.initUri.length > 0 ? `${playlist.initUri}\n${playlist.initByteRange}` : '');
            task.playlistText = refreshed.text;
            task.hlsPlaylistKey = refreshedKey;
            await store.updateTask(task);
            logInfo(`清单指纹一致（剥离签名），采用新签名续传，已完成 ${done} 片保留；HLS：分片 403，清单已刷新（第 ${refreshCount} 次），新地址续下第 ${done + 1}/${segments.length} 个分片`);
            // r562：重试同一批——while 手工推进下不推进 i 即原地重切
            continue;
          }
          if (slow) {
            // 慢速模式：每批之间歇一下，给 CDN 的限速留出恢复窗口
            await HlsDownloader.sleep(600);
          }
          // r385：unwritten 初值 = 本批已拉到内存的总字节（r543 改为按
          // 结算结果合计，含转暂存的部分）；写盘时逐片从 unwritten 扣减、
          // 把计数从「未写」挪到「已写」，见 writeOneBuf 的 afterWrite 说明。
          let unwritten: number = batchFetchedBytes;
          // r456：全批成功时 bufs 与 batch 等长（同旧版）；暂停/取消的前缀路径下
          // bufs 只含失败点之前的成功分片，写盘只跑这截，batch[j] 仍按原下标取。
          // r543：暂存模式下 bufs 为空（整批已转暂存），写盘由下面的
          // flushSpool 按序推进；非暂存模式逐片直写（writeOneBuf 与旧
          // 循环逐字同义，含 r385 的 downloadedSize 重锚时点）。
          for (let j = 0; j < bufs.length; j++) {
            const rawLen: number = bufs[j].byteLength;
            await writeOneBuf(batch[j], bufs[j], (): void => {
              // r385：下载计数 = 已落盘 written + 本批已拉到但还没写盘的 unwritten，
              // 全程单调不回跳；落盘真值仍是 written
              unwritten -= rawLen;
              task.downloadedSize = written + unwritten;
            });
          }
          // r543：暂存模式每批收尾冲刷一次（缺口已补时把存量按序写掉）
          // r553：冲刷后再踢一脚补抓泵，保持泵在主循环期常转（批头踢
          // 的那轮若已跑完，泵别停到下一批批头才续）
          if (spoolMode) {
            await flushSpool();
            kickRefillPump();
            maybeExitSpool();
          }
          if (stopAfterBatch) {
            // r456：暂停/取消收尾——与批次边界暂停同口径：进度对齐真实落盘
            // 字节后退出（fetch 期按到达字节累加过的计数在这里收敛回真值，
            // 被取消分片和缺口后的分片都不算已下），引擎 startTask 的尾巴
            // 随后走 onTaskPaused 对账；点继续就是全新一轮 start 续下。
            task.downloadedSize = written;
            this.endPassive(task.id);
            exitRound();
            return;
          }
          i += batch.length;
        }
        // r543：主循环走完后若还有挂起片（缺口之后的片都已暂存/写盘、
        // 只差挂起片本身）——进等待补片段：任务保持下载中、卡面显示
        // 「等待补片」；回到前台（与引擎「回前台自动续传」同一前台
        // 信号，这里直接查 isAppForeground）就补抓，补齐后冲刷收尾。
        // 在后台期间只低频轮询、不重试浏览器链、不空转；r556 起每轮
        // 轮询先探一次宿主在场（probeHostAlive），在场即与前台同待遇
        // 走补抓记账（根层宿主后台未必死，r561）——探针
        // 不在场才继续等。暂停/取消照常由标志接住。补抓连续 6 轮真
        // 尝试零进展才按原挂起错误收尾、回落现行引擎口径，不无限等。
        // r544：6 轮只计「真发出了抓取」的轮次——全轮未就绪秒败（抓取
        // 根本没发出去）不计阀值；轮次间隔改退避（2 秒起、零进展翻
        // 倍、上限 30 秒、补到片复位），杜绝 2 秒一轮的空转刷屏。
        if ((this.parkedSegs.get(task.id)?.size ?? 0) > 0) {
          logInfo(`挂起补片：任务 ${task.id} 主体已推进完，还有 ${this.parkedSegs.get(task.id)?.size ?? 0} 片挂起，等待补抓（回前台或后台宿主在场即补）`);
          this.setParkedWait(task, true);
          let noProgressPasses: number = 0;
          let backoffMs: number = 2000;
          // r705+：前台宿主僵死自愈——补片泵连续多轮「未就绪、未发出抓取」
          // （各级回 WEBVIEW_DETACHED / 会话已关闭 / 宿主已分离，抓取根本没
          // 发出去）时，现实机实证会卡到用户手动「暂停→继续」才恢复：那一步
          // 的本质是 endPassive 清死会话、下一轮 startSession 重新导航宿主页+
          // 起播。这里把同一动作自动化，对所有走旁听补片的站通用；带次数上
          // 限防死循环，补到片即清零。后台有 r556 自愈分支，这里只管前台。
          let notReadyStreak: number = 0;
          let hostRebuildCount: number = 0;
          const HOST_REBUILD_MAX: number = 3;
          while ((this.parkedSegs.get(task.id)?.size ?? 0) > 0) {
            if (this.cancelFlags.has(task.id) || this.pauseFlags.has(task.id)) {
              task.downloadedSize = written;
              this.endPassive(task.id);
              exitRound();
              return;
            }
            // r556：可补抓 = 在前台，或后台但宿主探针在场（每轮现探、
            // 探针顺带刷新 SniffHost 后台在场标记供起轮门同步查）
            let canRefill: boolean = WebViewFetcher.isAppForeground();
            if (!canRefill) {
              canRefill = await CdpPassiveSniffer.probeHostAlive();
            }
            if (canRefill) {
              // r553：等补抓泵的一轮结果记账（主循环期已跑完的轮取最
              // 近一份、无现成的当场起一轮并等），安全阀计数与退避口
              // 径与旧同步补抓逐项一致（见 kickRefillPump 注）
              const res: ParkedFillResult = await waitRefillPass();
              await flushSpool();
              if ((this.parkedSegs.get(task.id)?.size ?? 0) === 0) {
                break;
              }
              if (res.filled > 0) {
                noProgressPasses = 0;
                notReadyStreak = 0;
                backoffMs = 2000;
              } else if (res.realAttempt) {
                noProgressPasses++;
                notReadyStreak = 0;
                if (noProgressPasses >= 6) {
                  throw this.parkedErrors.get(task.id) ??
                    new Error(`${ERR_WEBVIEW_UNAVAILABLE}: 挂起分片补抓无进展`);
                }
                backoffMs = Math.min(backoffMs * 2, 30000);
              } else {
                // r705+：前台连续 3 轮未就绪（抓取没发出去）= 宿主僵死，
                // 自动重建一次宿主（等价于用户手动暂停→继续）。
                notReadyStreak++;
                backoffMs = Math.min(backoffMs * 2, 30000);
                if (notReadyStreak >= 3 && WebViewFetcher.isAppForeground() &&
                  hostRebuildCount >= HOST_REBUILD_MAX) {
                  throw new Error(`${ERR_WEBVIEW_UNAVAILABLE}: 挂起补片宿主重建 ${hostRebuildCount} 次后仍连续 3 轮未就绪`);
                }
                if (notReadyStreak >= 3 && WebViewFetcher.isAppForeground() &&
                  hostRebuildCount < HOST_REBUILD_MAX) {
                  hostRebuildCount++;
                  notReadyStreak = 0;
                  logWarn(`挂起补片：任务 ${task.id} 连续未就绪、宿主疑似僵死——自动重建宿主（第 ${hostRebuildCount}/${HOST_REBUILD_MAX} 次，等价于暂停→继续）`);
                  // 先尝试 onActive 再激活（分离时抛错即分离信号），再清死会话：
                  // 下一轮 startSession 会重新导航宿主页 + 起播，补齐这几片。
                  SniffHost.reactivate();
                  CdpPassiveSniffer.stopSession(task.id);
                  backoffMs = 2000;
                }
              }
            } else {
              backoffMs = 2000;
            }
            await HlsDownloader.sleep(backoffMs);
          }
          await flushSpool();
          this.setParkedWait(task, false);
          logInfo(`挂起补片：任务 ${task.id} 挂起分片已全部补齐，继续收尾`);
        }
        // r550：收尾前完整性兜底——主循环与补片段都走完后，若写盘点仍
        // 未追平分片总数（暂存还压着没冲掉的片、或任何未预见的丢片），
        // 宁可显式失败走重试，也绝不把残缺文件按完成收尾
        if (spoolMode) {
          await flushSpool();
        }
        if (done < segments.length) {
          throw new Error(`HLS 写盘未追平：已写 ${done}/${segments.length} 片（缺口未补齐），不收尾防产出残缺文件`);
        }
      } finally {
        fs.closeSync(fd);
      }
      // r614：独立音轨合并（无音轨时内部直接返回 true）。暂停返回 false：
      // 本轮静默退出不报完成，续传走 alreadyDone 路径补合并。音轨下载/
      // 合并失败抛错进 catch 明确报失败（视频文件保留，续传只重试音轨），
      // 绝不静默产出无声成片冒充成功。
      const mergedAudio: boolean = await this.downloadAudioAndMerge(task, hooks);
      if (!mergedAudio) {
        this.endPassive(task.id);
        exitRound();
        return;
      }
      // 合并完成后大小即最终大小：写进 totalSize，列表显示才不会“大小未知”
      let finalSize: number = 0;
      try {
        const stat: fs.Stat = fs.statSync(task.filePath);
        if (!stat.isFile()) {
          throw new Error('HLS 最终文件校验失败：目标不是普通文件');
        }
        finalSize = stat.size;
      } catch (e) {
        const text: string = HlsDownloader.errorText(e);
        if (text.indexOf('HLS 最终文件校验失败') === 0) {
          throw e as Error;
        }
        throw new Error(`HLS 最终文件状态读取失败：${text}`);
      }
      if (finalSize <= 0) {
        throw new Error(`HLS 最终文件校验失败：文件大小为 ${finalSize} B`);
      }
      task.downloadedSize = finalSize;
      task.totalSize = finalSize;
      this.segmentProgress.delete(task.id);
      this.displayArrived.delete(task.id);
      this.endPassive(task.id);
      // r535：任务已完成，落盘的 browserOnly 标记随之清理（防陈旧条目
      // 在任务 id 意外复用时误导新任务；id 本身是时间戳+随机后缀）
      this.clearPersistedBrowserOnlyMark(task);
      // r550：任务已完成，写盘真相随之清理（成品文件即最终真相）
      this.deleteWriteTruth(task);
      // r543：收尾清挂起/暂存状态（正常走完时两集必已空，这里兜底清
      // 短路闩与最近错误）并注销本轮回调
      this.clearParkedStateById(task.id);
      exitRound();
      hooks.onComplete(task);
    } catch (e) {
      exitRound();
      this.segmentProgress.delete(task.id);
      this.displayArrived.delete(task.id);
      this.endPassive(task.id);
      // r216：别直接取 (e as Error).message——有些错误不是 Error 实例、或 message 本身是对象，
      // 拼进日志就变成 “[object Object]”，真实原因全丢了。先转成可读字符串。
      let msg: string = HlsDownloader.errorText(e);
      // r634：SAMPLE-AES 自研 CTR 解密终局失败（同片 3 次降级重拉仍炸，
      // 或密钥/PES/样本结构异常）→ FFmpeg 本地清单兜底：原始分片落沙箱
      // + 本地 .m3u8（保留 EXT-X-KEY/IV/MAP）+ remux 解密转封装。
      // 兜底成功按正常完成收尾；兜底也失败/暂停取消则回原失败口径。
      // 仅主轨 SAMPLE-AES 触发，AES-128/256 与其它失败不进此路。
      if (msg.indexOf('SAMPLE-AES') >= 0 &&
        msg.indexOf('HLS 独立音轨阶段失败') < 0 && playlistForFallback !== null &&
        !this.pauseFlags.has(task.id) && !this.cancelFlags.has(task.id)) {
        const fbOk: boolean = await this.trySampleAesFfmpegFallback(task, playlistForFallback, hooks);
        if (fbOk) {
          return;
        }
        if (this.pauseFlags.has(task.id) || this.cancelFlags.has(task.id)) {
          logInfo('SAMPLE-AES FFmpeg 兜底期间被暂停/取消，静默退出不报失败');
          return;
        }
      }
      // 403 到这里还没恢复：签名地址已过期（重拉清单也 403）或 CDN 拦住了所有客户端——
      // 重新抓一条新链接才有机会下，别让用户对着一句干巴巴的“HTTP 403”猜。
      // r225：别只写“已过期”——08:40 日志的 403 不是签名过期（签名还有效），
      // 是 CDN 把下载器当成非浏览器客户端拦了；只写过期会让用户以为重抓就行。
      const hinted: boolean = msg.indexOf('HTTP 403') >= 0;
      if (hinted) {
        msg = `${msg}（服务器拒绝了请求：链接可能已过期，或下载器被识别为非浏览器客户端，请回页面重新抓取）`;
      }
      logWarn(`HLS 下载失败: ${msg}`);
      hooks.onFailed(task, msg);
      throw hinted ? new Error(msg) : (e instanceof Error ? e : new Error(msg));
    }
  }

  /**
   * r634：SAMPLE-AES FFmpeg 本地清单兜底（自研 CTR 终局失败才进）。
   * 取舍：CTR 是主路（分片级续传、真相账、暂停语义都长在它上面，
   * 不回退）；FFmpeg 路要整表重拉原始分片、无续传，只作解密结构
   * 异常时的最后手段。原始分片落任务临时子目录 sampleaes/ 并改名
   * 标准扩展（.ts/.m4s，等价 -allowed_extensions ALL），密钥落本地
   * key 文件，生成保留 EXT-X-KEY（METHOD/IV）/EXT-X-MAP/
   * EXT-X-BYTERANGE 的本地 .m3u8，MediaConverter.remuxLocalHls
   * （-c copy +faststart）解密转封装到 .mp4。成功：成品落位（.ts
   * 改名 .mp4 查重）+ 独立音轨合并 + 正常完成回调，返回 true；
   * 任一步失败/暂停/取消：清理临时目录、返回 false 回原失败口径。
   */
  private async trySampleAesFfmpegFallback(task: DownloadTaskInfo,
    playlist: HlsPlaylist, hooks: HlsHooks): Promise<boolean> {
    const segs: HlsSegment[] = playlist.segments;
    if (segs.length === 0) {
      return false;
    }
    const dir: string = `${TempDirs.taskTempDir(task)}/sampleaes`;
    const cleanup = (): void => {
      try {
        const names: string[] = fs.listFileSync(dir);
        for (const name of names) {
          try {
            fs.unlinkSync(`${dir}/${name}`);
          } catch (e) {
            // 单文件删不掉不阻断其余清理
          }
        }
        fs.rmdirSync(dir);
      } catch (e) {
        // 目录不存在/删不掉由任务临时清理兜底
      }
    };
    try {
      logWarn(`SAMPLE-AES 自研解密失败，转 FFmpeg 本地清单兜底：共 ${segs.length} 片整表重拉`);
      cleanup();
      fs.mkdirSync(dir, true);
      const isFmp4: boolean = playlist.initUri.length > 0;
      const segExt: string = isFmp4 ? 'm4s' : 'ts';
      // 密钥落本地（同 URI 只拉一次；优先内存缓存）
      const keyNames: Map<string, string> = new Map<string, string>();
      for (const seg of segs) {
        if (seg.keyUri.length === 0 || keyNames.has(seg.keyUri)) {
          continue;
        }
        let key: Uint8Array | undefined = this.keyCache.get(seg.keyUri);
        if (!key) {
          const headers: Record<string, string> = this.headersFor(task, seg.keyUri);
          key = new Uint8Array(await this.fetchKeyBuffer(seg.keyUri, headers, task));
          this.keyCache.set(seg.keyUri, key);
        }
        const keyName: string = `key_${keyNames.size}.bin`;
        const kf: fs.File = fs.openSync(`${dir}/${keyName}`,
          fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
        try {
          writeFully(kf.fd, key.buffer as ArrayBuffer);
        } finally {
          fs.closeSync(kf.fd);
        }
        keyNames.set(seg.keyUri, keyName);
      }
      if (isFmp4) {
        const initBuf: ArrayBuffer = await this.fetchInitSegment(
          playlist.initUri, playlist.initByteRange, task);
        const inf: fs.File = fs.openSync(`${dir}/init.mp4`,
          fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
        try {
          writeFully(inf.fd, initBuf);
        } finally {
          fs.closeSync(inf.fd);
        }
      }
      // 4 路并发重拉原始分片落本地（TS 先剥伪装头，FFmpeg 认不出伪装）
      let nextFetch: number = 0;
      let fetched: number = 0;
      let stopWorkers: boolean = false;
      let firstWorkerError: Error | null = null;
      const worker = async (): Promise<void> => {
       try {
        while (nextFetch < segs.length) {
          if (stopWorkers || this.cancelFlags.has(task.id) || this.pauseFlags.has(task.id)) {
            return;
          }
          const idx: number = nextFetch;
          nextFetch++;
          const seg: HlsSegment = segs[idx];
          const raw: ArrayBuffer = await this.fetchSegment(task, seg);
          let data: Uint8Array = new Uint8Array(raw);
          if (!isFmp4) {
            const strip: TsStripResult = stripTsDisguiseHeader(data);
            if (strip.stripped > 0) {
              data = strip.data;
            }
          }
          const sf: fs.File = fs.openSync(`${dir}/seg_${idx}.${segExt}`,
            fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
          try {
            writeFully(sf.fd, data.buffer as ArrayBuffer);
          } finally {
            fs.closeSync(sf.fd);
          }
          fetched++;
          hooks.onProgress(task, fetched, segs.length);
        }
       } catch (e) {
        if (firstWorkerError === null) {
          firstWorkerError = HttpClient.normalizeError(e as Object);
        }
        stopWorkers = true;
       }
      };
      const workers: Promise<void>[] = [];
      for (let w: number = 0; w < Math.min(4, segs.length); w++) {
        workers.push(worker());
      }
      await Promise.all(workers);
      if (firstWorkerError !== null) {
        throw firstWorkerError as Error;
      }
      if (this.cancelFlags.has(task.id) || this.pauseFlags.has(task.id) ||
        fetched < segs.length) {
        logWarn(`SAMPLE-AES FFmpeg 兜底中断：已拉 ${fetched}/${segs.length} 片，回原失败口径`);
        cleanup();
        return false;
      }
      // 本地清单：保留 EXT-X-KEY/IV、EXT-X-MAP、EXT-X-BYTERANGE
      let maxDur: number = 0;
      for (const seg of segs) {
        if (seg.duration > maxDur) {
          maxDur = seg.duration;
        }
      }
      let text: string = '#EXTM3U\n#EXT-X-VERSION:7\n' +
        `#EXT-X-TARGETDURATION:${Math.max(1, Math.ceil(maxDur))}\n` +
        '#EXT-X-MEDIA-SEQUENCE:0\n';
      if (isFmp4) {
        text += '#EXT-X-MAP:URI="init.mp4"\n';
      }
      let curKeySig: string = '';
      for (let i: number = 0; i < segs.length; i++) {
        const seg: HlsSegment = segs[i];
        const keySig: string = seg.keyUri.length > 0 ?
          `${seg.keyMethod}|${seg.keyUri}|${seg.keyIv}` : '';
        if (keySig !== curKeySig) {
          curKeySig = keySig;
          if (keySig.length === 0) {
            text += '#EXT-X-KEY:METHOD=NONE\n';
          } else {
            const keyName: string = keyNames.get(seg.keyUri) ?? '';
            text += `#EXT-X-KEY:METHOD=${seg.keyMethod},URI="${keyName}"` +
              (seg.keyIv.length > 0 ? `,IV=0x${seg.keyIv}` : '') + '\n';
          }
        }
        text += `#EXTINF:${seg.duration > 0 ? seg.duration : maxDur},\nseg_${i}.${segExt}\n`;
      }
      text += '#EXT-X-ENDLIST\n';
      const m3u8Path: string = `${dir}/local.m3u8`;
      const mf: fs.File = fs.openSync(m3u8Path,
        fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
      try {
        writeTextFully(mf.fd, text);
      } finally {
        fs.closeSync(mf.fd);
      }
      const outTmp: string = `${dir}/out.mp4`;
      await MediaConverter.remuxLocalHls(m3u8Path, outTmp);
      if (this.cancelFlags.has(task.id) || this.pauseFlags.has(task.id)) {
        logWarn('SAMPLE-AES FFmpeg 转封装期间被暂停/取消，产物不落位');
        cleanup();
        return false;
      }
      const outSize: number = fs.statSync(outTmp).size;
      if (outSize <= 0) {
        throw new Error('FFmpeg 本地清单解密产物为空');
      }
      // 成品落位：.ts 改名 .mp4（查重防覆盖他人文件，同 fMP4 口径）
      if (task.filePath.toLowerCase().endsWith('.ts')) {
        const outDir: string = task.filePath.substring(0, task.filePath.lastIndexOf('/'));
        const base: string = task.fileName.substring(0, task.fileName.length - 3);
        let mp4Name: string = `${base}.mp4`;
        let mp4Path: string = `${outDir}/${mp4Name}`;
        let n: number = 1;
        while (HlsDownloader.fileExists(mp4Path) && n <= 999) {
          mp4Name = `${base} (${n}).mp4`;
          mp4Path = `${outDir}/${mp4Name}`;
          n++;
        }
        if (HlsDownloader.fileExists(mp4Path)) {
          mp4Name = `${base} (${Date.now()}_${Math.floor(Math.random() * 1000000)}).mp4`;
          mp4Path = `${outDir}/${mp4Name}`;
        }
        const oldTsPath: string = task.filePath;
        task.fileName = mp4Name;
        task.filePath = mp4Path;
        TempDirs.moveTo(outTmp, task.filePath);
        try {
          fs.unlinkSync(oldTsPath);
          logInfo(`SAMPLE-AES FFmpeg 兜底：原 .ts 部分文件已清理 ${oldTsPath}`);
        } catch (e) {
          logWarn(`SAMPLE-AES FFmpeg 兜底：原 .ts 部分文件清理失败: ${HlsDownloader.errorText(e)}`);
        }
      } else {
        TempDirs.moveTo(outTmp, task.filePath);
      }
      cleanup();
      task.hlsDoneSegments = segs.length;
      task.hlsBytesDone = outSize;
      task.downloadedSize = outSize;
      task.totalSize = outSize;
      const store: DownloadStore = DownloadStore.getInstance();
      await store.updateTask(task);
      // 独立音轨照常合并；暂停返回 false 时静默退出、续传补合并
      const mergedAudio: boolean = await this.downloadAudioAndMerge(task, hooks);
      if (!mergedAudio) {
        return true;
      }
      let finalSize: number = 0;
      try {
        const fst: fs.Stat = fs.statSync(task.filePath);
        if (!fst.isFile()) {
          throw new Error('HLS FFmpeg 兜底最终文件校验失败：目标不是普通文件');
        }
        finalSize = fst.size;
      } catch (e) {
        const text: string = HlsDownloader.errorText(e);
        if (text.indexOf('HLS FFmpeg 兜底最终文件校验失败') === 0) {
          throw e as Error;
        }
        throw new Error(`HLS FFmpeg 兜底最终文件状态读取失败：${text}`);
      }
      if (finalSize <= 0) {
        throw new Error(`HLS FFmpeg 兜底最终文件校验失败：文件大小为 ${finalSize} B`);
      }
      task.hlsBytesDone = finalSize;
      task.downloadedSize = finalSize;
      task.totalSize = finalSize;
      this.clearPersistedBrowserOnlyMark(task);
      this.deleteWriteTruth(task);
      this.clearParkedStateById(task.id);
      logInfo(`SAMPLE-AES FFmpeg 本地清单兜底成功: ${task.fileName}（${finalSize} B）`);
      hooks.onComplete(task);
      return true;
    } catch (e) {
      logWarn(`SAMPLE-AES FFmpeg 本地清单兜底失败，回原失败口径: ${HlsDownloader.errorText(e)}`);
      cleanup();
      return false;
    }
  }

  /**
   * r614：EXT-X-MEDIA 独立音轨下载 + 合并。task.audioUrl 为音轨清单地址
   * （主清单解析时落库）；为空直接返回 true（单流逻辑不变）。
   * 音轨分片复用 fetchSegment 全链（Aria2/原生/会话头/浏览器/uTLS 按任务
   * 标记走）+ 同款解密（AES/SAMPLE-AES）+ fMP4 init 先行，4 路并发按序
   * 落临时文件；再 MediaConverter.mergeAudioVideo 流复制合并（r587 DASH
   * 同款）。成品统一 .mp4：视频 .ts 时合并产物改名 .mp4 并删 .ts；
   * 视频已是 .mp4 时合并到临时文件再替换。
   * 返回 false = 用户暂停/取消（调用方静默退出，续传补合并）；
   * 音轨解析/下载/合并失败抛错（调用方报任务失败，视频保留）。
   * 音轨本身不做分片级续传：失败/暂停后重拉整条音轨（音轨体积远小于
   * 视频），临时文件每轮截断重写、成功/失败均清理。
   */
  private async downloadAudioAndMerge(task: DownloadTaskInfo,
    hooks?: HlsHooks): Promise<boolean> {
    if (task.audioUrl.length === 0) {
      return true;
    }
    // r616：阶段状态写任务运行时字段并经回调刷卡面/通知；无论成功/暂停/
    // 失败，finally 统一清阶段（续传重进时重新置位），不残留假阶段。
    task.audioStage = 'audio';
    task.audioDoneSegments = 0;
    task.audioTotalSegments = 0;
    if (hooks && hooks.onAudioStage) {
      hooks.onAudioStage(task);
    }
    try {
      return await this.downloadAudioAndMergeInner(task, hooks);
    } catch (e) {
      throw new Error(`HLS 独立音轨阶段失败：${HlsDownloader.errorText(e)}`);
    } finally {
      task.audioStage = '';
      task.audioDoneSegments = 0;
      task.audioTotalSegments = 0;
    }
  }

  private async downloadAudioAndMergeInner(task: DownloadTaskInfo,
    hooks?: HlsHooks): Promise<boolean> {
    const store: DownloadStore = DownloadStore.getInstance();
    const dir: string = task.filePath.substring(0, task.filePath.lastIndexOf('/'));
    const audioTmp: string = `${TempDirs.taskTempDir(task)}/.hls_audio_${task.id}.tmp`;
    const mergedTmp: string = `${TempDirs.taskTempDir(task)}/.hls_merged_${task.id}_${Date.now()}_${Math.floor(Math.random() * 1000000)}.mp4`;
    logInfo(`独立音轨：开始拉音轨清单 ${redactUrlForLog(task.audioUrl)}`);
    let audioPlaylist: HlsPlaylist;
    try {
      audioPlaylist = await this.parsePlaylist(task.audioUrl, task);
    } catch (e) {
      throw new Error(`独立音轨清单拉取失败（视频已下完保留，续传重试音轨）: ${HlsDownloader.errorText(e)}`);
    }
    const segs: HlsSegment[] = audioPlaylist.segments;
    if (segs.length === 0) {
      throw new Error('独立音轨清单中没有分片（视频已下完保留，续传重试音轨）');
    }
    logInfo(`独立音轨：音轨共 ${segs.length} 片${audioPlaylist.initUri.length > 0 ? '（fMP4）' : ''}，开始下载`);
    task.audioTotalSegments = segs.length;
    if (hooks && hooks.onAudioStage) {
      hooks.onAudioStage(task);
    }
    try {
      fs.truncateSync(audioTmp, 0);
    } catch (e) {
      // 不存在，下面 open 创建
    }
    let fd: number = -1;
    try {
      fd = fs.openSync(audioTmp,
        fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC).fd;
    } catch (e) {
      throw new Error(`独立音轨临时文件打开失败: ${HlsDownloader.errorText(e)}`);
    }
    let audioBytes: number = 0;
    try {
      if (audioPlaylist.initUri.length > 0) {
        const initBuf: ArrayBuffer = await this.fetchInitSegment(
          audioPlaylist.initUri, audioPlaylist.initByteRange, task);
        const initData: Uint8Array = new Uint8Array(initBuf);
        writeFully(fd, initData.buffer as ArrayBuffer);
        audioBytes += initData.byteLength;
      }
      // 4 路工人并发拉取、按序写盘（乱序到手先暂存内存，音轨片小）
      const bufs: Map<number, Uint8Array> = new Map<number, Uint8Array>();
      let nextFetch: number = 0;
      let nextWrite: number = 0;
      let bufferedBytes: number = 0;
      let stopWorkers: boolean = false;
      let firstWorkerError: Error | null = null;
      const worker = async (): Promise<void> => {
       try {
        while (nextFetch < segs.length) {
          if (stopWorkers || this.cancelFlags.has(task.id) || this.pauseFlags.has(task.id)) {
            return;
          }
          if (nextFetch - nextWrite >= 16 || bufferedBytes >= 32 * 1024 * 1024) {
            await HlsDownloader.sleep(50);
            continue;
          }
          const idx: number = nextFetch;
          nextFetch++;
          const seg: HlsSegment = segs[idx];
          const raw: ArrayBuffer = await this.fetchSegment(task, seg);
          let data: Uint8Array = new Uint8Array(raw);
          // r634：独立音轨补 TS 伪装头剥离（与主轨 writeOneBuf 同口径：
          // SAMPLE-AES TS 解密靠首字节 0x47 分流须解密前剥，解密后/无加密
          // 落盘前再剥；fMP4 initUri 非空不剥）
          if (audioPlaylist.initUri.length === 0 && seg.keyMethod.startsWith('SAMPLE-AES')) {
            const pre: TsStripResult = stripTsDisguiseHeader(data);
            if (pre.stripped > 0) {
              logInfo(`TS 伪装头剥离：音轨分片 ${seg.index} 解密前裁掉 ${pre.stripped} B`);
              data = pre.data;
            }
          }
          if (seg.keyUri.length > 0) {
            data = seg.keyMethod.startsWith('SAMPLE-AES') ?
              await this.decryptSampleAes(data, seg, task) :
              await this.decryptSegment(data, seg, task);
          }
          if (audioPlaylist.initUri.length === 0) {
            const strip: TsStripResult = stripTsDisguiseHeader(data);
            if (strip.stripped > 0) {
              logInfo(`TS 伪装头剥离：音轨分片 ${seg.index} 裁掉 ${strip.stripped} B 伪装头`);
              data = strip.data;
            }
          }
          bufs.set(idx, data);
          bufferedBytes += data.byteLength;
          while (bufs.has(nextWrite)) {
            const chunk: Uint8Array = bufs.get(nextWrite) as Uint8Array;
            bufs.delete(nextWrite);
            bufferedBytes -= chunk.byteLength;
            writeFully(fd, chunk.buffer as ArrayBuffer);
            audioBytes += chunk.byteLength;
            nextWrite++;
            task.audioDoneSegments = nextWrite;
            if (hooks && hooks.onAudioStage) {
              hooks.onAudioStage(task);
            }
            if (nextWrite % 50 === 0 || nextWrite === segs.length) {
              logInfo(`独立音轨：已下 ${nextWrite}/${segs.length} 片（${audioBytes} B）`);
            }
          }
        }
       } catch (e) {
        if (firstWorkerError === null) {
          firstWorkerError = HttpClient.normalizeError(e as Object);
        }
        stopWorkers = true;
       }
      };
      const workers: Promise<void>[] = [];
      for (let w: number = 0; w < Math.min(4, segs.length); w++) {
        workers.push(worker());
      }
      await Promise.all(workers);
      if (firstWorkerError !== null) {
        throw firstWorkerError as Error;
      }
      if (this.cancelFlags.has(task.id) || this.pauseFlags.has(task.id)) {
        logInfo('独立音轨：下载中被暂停/取消，音轨临时文件清理，续传时重拉音轨合并');
        return false;
      }
      if (nextWrite < segs.length) {
        throw new Error(`独立音轨分片未下全（${nextWrite}/${segs.length}）`);
      }
    } catch (e) {
      if (this.cancelFlags.has(task.id) || this.pauseFlags.has(task.id)) {
        logInfo('独立音轨：下载中被暂停/取消，音轨临时文件清理，续传时重拉音轨合并');
        return false;
      }
      try { fs.unlinkSync(audioTmp); } catch (e2) { /* 不存在 */ }
      try { fs.unlinkSync(mergedTmp); } catch (e2) { /* 不存在 */ }
      throw new Error(`独立音轨下载失败（视频已下完保留，续传重试音轨）: ${HlsDownloader.errorText(e)}`);
    } finally {
      try {
        fs.closeSync(fd);
      } catch (e) {
        // 已关
      }
      if (this.cancelFlags.has(task.id) || this.pauseFlags.has(task.id) ||
        audioBytes === 0) {
        try {
          fs.unlinkSync(audioTmp);
        } catch (e) {
          // 不存在
        }
      }
    }
    logInfo(`独立音轨：音轨下完 ${audioBytes} B，开始与视频合并（流复制）`);
    task.audioStage = 'merge';
    if (hooks && hooks.onAudioStage) {
      hooks.onAudioStage(task);
    }
    try {
      await MediaConverter.mergeAudioVideo(task.filePath, audioTmp, mergedTmp);
    } catch (e) {
      try {
        fs.unlinkSync(audioTmp);
      } catch (e2) {
        // 不存在
      }
      try {
        fs.unlinkSync(mergedTmp);
      } catch (e2) {
        // 不存在
      }
      throw new Error(`独立音轨合并失败（视频已下完保留，续传重试合并）: ${HlsDownloader.errorText(e)}`);
    }
    if (this.cancelFlags.has(task.id) || this.pauseFlags.has(task.id)) {
      logWarn('独立音轨：合并期间被暂停/取消，产物不落位，续传时重拉音轨合并');
      try { fs.unlinkSync(audioTmp); } catch (e) { /* 不存在 */ }
      try { fs.unlinkSync(mergedTmp); } catch (e) { /* 不存在 */ }
      return false;
    }
    // 合并产物落位：统一 .mp4。视频 .ts → 产物改名同基名 .mp4（查重）、删 .ts；
    // 视频已 .mp4 → 产物替换原文件。
    const lower: string = task.filePath.toLowerCase();
    if (lower.endsWith('.ts')) {
      let mp4Name: string = task.fileName.substring(0, task.fileName.length - 3) + '.mp4';
      let mp4Path: string = task.filePath.substring(0, task.filePath.length - 3) + '.mp4';
      const base: string = mp4Name.substring(0, mp4Name.length - 4);
      let n: number = 1;
      while (HlsDownloader.fileExists(mp4Path) && n <= 999) {
        mp4Name = `${base} (${n}).mp4`;
        mp4Path = `${dir}/${mp4Name}`;
        n++;
      }
      if (HlsDownloader.fileExists(mp4Path)) {
        mp4Name = `${base} (${Date.now()}_${Math.floor(Math.random() * 1000000)}).mp4`;
        mp4Path = `${dir}/${mp4Name}`;
      }
      try {
        TempDirs.moveTo(mergedTmp, mp4Path);
      } catch (e) {
        try { fs.unlinkSync(audioTmp); } catch (e2) { /* 不存在 */ }
        try { fs.unlinkSync(mergedTmp); } catch (e2) { /* 不存在 */ }
        throw new Error(`独立音轨合并产物落位失败: ${HlsDownloader.errorText(e)}`);
      }
      try {
        fs.unlinkSync(task.filePath);
      } catch (e) {
        logWarn(`独立音轨：合并完成但删无声 .ts 失败（成品 ${mp4Path} 已就绪）: ${HlsDownloader.errorText(e)}`);
      }
      task.fileName = mp4Name;
      task.filePath = mp4Path;
    } else {
      try {
        TempDirs.moveTo(mergedTmp, task.filePath);
      } catch (e) {
        try { fs.unlinkSync(audioTmp); } catch (e2) { /* 不存在 */ }
        try { fs.unlinkSync(mergedTmp); } catch (e2) { /* 不存在 */ }
        throw new Error(`独立音轨合并产物落位失败: ${HlsDownloader.errorText(e)}`);
      }
    }
    try {
      fs.unlinkSync(audioTmp);
    } catch (e) {
      // 不存在
    }
    task.audioUrl = '';
    await store.updateTask(task);
    logInfo(`独立音轨：合并完成，成品 ${task.filePath}`);
    return true;
  }

  /** 文件是否存在（改名查重、续传判定用） */
  private static fileExists(path: string): boolean {
    try {
      return fs.accessSync(path);
    } catch (e) {
      return false;
    }
  }

  /** r585：剥离 URI 的 Query 与 fragment（签名参数），只留 scheme+host+path。
   * 保留 host 是刻意的：换 CDN 域名仍判换清单（防把另一条流拼到旧文件后），
   * 代价是同内容换域名续传会被放弃整任务重下——安全侧取舍。 */
  private static stripUriQuery(uri: string): string {
    let end: number = uri.length;
    const q: number = uri.indexOf('?');
    if (q >= 0 && q < end) {
      end = q;
    }
    const frag: number = uri.indexOf('#');
    if (frag >= 0 && frag < end) {
      end = frag;
    }
    return uri.substring(0, end);
  }

  /**
   * 清单指纹 v2（r585）：分片总数 + 首/尾分片、首个密钥、初始化分片的
   * 剥离签名后路径（host+path）做哈希。签名过期重抓清单只换 Query、
   * 指纹不变，续传保留已落盘分片、新签名自然映射到未下载分片；
   * 换变体/换 CDN/插广告分片（路径或总数变）仍判换内容整任务重下。
   * 格式 `${总数}_v2_${哈希}`，与旧格式 `${总数}_${哈希}` 可区分，
   * 旧库指纹走迁移判定（见 isLegacyPlaylistKey）。
   */
  private static playlistKey(playlist: HlsPlaylist): string {
    const segs: HlsSegment[] = playlist.segments;
    if (segs.length === 0) {
      return '';
    }
    let h: number = 5381;
    const mix = (text: string): void => {
      for (let i = 0; i < text.length; i++) {
        h = (h * 33 + text.charCodeAt(i)) % 2147483647;
      }
      h = (h * 33 + 124) % 2147483647;
    };
    mix(HlsDownloader.stripUriQuery(playlist.initUri));
    mix(playlist.initByteRange);
    for (const seg of segs) {
      mix(HlsDownloader.stripUriQuery(seg.uri));
      mix(seg.byteRange);
      mix(seg.keyMethod);
      mix(HlsDownloader.stripUriQuery(seg.keyUri));
      mix(seg.keyIv);
    }
    return `${segs.length}_v3_${h.toString(16)}`;
  }

  /** r585：旧格式指纹（无 _v2_）且分片总数与当前清单一致——旧哈希含
   * Query 无法反推路径比对，迁移判定只能核总数；总数一致即按同清单
   * 接受并在 start 里把存值升级为 v2（一次性）。总数不一致仍判换内容。 */
  private static isLegacyPlaylistKey(key: string, segCount: number): boolean {
    if (key.length === 0 || key.indexOf('_v3_') >= 0) {
      return false;
    }
    const us: number = key.indexOf('_');
    if (us <= 0) {
      return false;
    }
    return parseInt(key.substring(0, us), 10) === segCount;
  }

  /** 拉一个 m3u8 清单的正文：Aria2 → 原生（带任务存的会话）→ 原生+会话头
   * （r514，实时会话）→ 浏览器上下文链。
   * r513：任一通道返回空正文都不算成功、继续下一级——旧版导航取流返回空串时
   * 整条链被短路，parsePlaylistContent 拿到空串后把任务误报成「播放列表为空」
   * （2026-12-05 真机日志）。全链走完仍拿不到正文时抛真实错误，不抛空正文。
   * r519：浏览器上下文链按「人在哪」分流——前台但浏览器页不在（回首页/切
   * 页签）走宿主链（fetchPlaylistViaHostChain，整链在常驻宿主上跑）；人在
   * 浏览器页或真后台走原链不变。 */
  /**
   * r534：已打标任务的清单先试「uTLS 直拉」取正文（fetchPlaylistText 的
   * 前置级）：桥 utlsFetchToFile 落盘到任务目录临时文件再读回解码，头用
   * 任务会话头（sessionHeadersFor，与分片同源）。成功返回正文；任何失败
   * （桥不可用/非 2xx/异常/空正文）只打一行回落日志、返回 ''，由
   * fetchPlaylistText 落回现行链——本函数绝不抛错。成功/回落各一行
   * 「清单（uTLS）」前缀日志。不设判死门：uTLS 分片级判死（如 BYTERANGE
   * 任务）不代表清单拉不到，逐次一试的成本只是一次快速失败。
   */
  private async fetchPlaylistViaUtls(playlistUrl: string, task: DownloadTaskInfo): Promise<string> {
    const tmpPath: string = `${TempDirs.taskTempDir(task)}/.hls_utls_playlist_${task.id}_${Date.now()}_${++HlsDownloader.fetchTmpSeq}.tmp`;
    let failReason: string = '';
    try {
      const bridge: typeof import('./UtlsProbeBridge') | null = await HlsDownloader.getUtls();
      if (!bridge) {
        failReason = '桥不可用';
      } else {
        const session: SessionHeaderSet = this.sessionHeadersFor(task, playlistUrl);
        const ua: string = session.headers['User-Agent'] ?? '';
        const cookie: string = session.headers['Cookie'] ?? '';
        const resultText: string = await bridge.utlsFetchToFileText(playlistUrl, task.referer,
          cookie, ua, tmpPath);
        // r535：清单路同样记账证书放宽（与分片级共用每任务一次的明示日志）
        this.noteUtlsCertRelaxed(task, resultText);
        const statusMatch: RegExpExecArray | null = /^STATUS: (\d+)$/m.exec(resultText);
        const status: number = statusMatch ? parseInt(statusMatch[1], 10) : -1;
        const errMatch: RegExpExecArray | null = /^ERROR: (.*)$/m.exec(resultText);
        if (status >= 200 && status < 300 && !errMatch) {
          // 读 Go 侧落下的清单文件（与分片级同口径：读完在 finally 删）
          const stat: fs.Stat = fs.statSync(tmpPath);
          if (stat.size <= 0) {
            failReason = '落盘的清单是空文件';
          } else {
            const f: fs.File = fs.openSync(tmpPath, fs.OpenMode.READ_ONLY);
            let buf: ArrayBuffer;
            try {
              buf = new ArrayBuffer(stat.size);
              readFullyExact(f.fd, buf);
            } finally {
              fs.closeSync(f);
            }
            const body: string = new util.TextDecoder().decodeToString(new Uint8Array(buf));
            if (body.trim().length > 0) {
              logInfo(`清单（uTLS）：取到正文（${body.length} 字符）: ${redactUrlForLog(playlistUrl)}`);
              return body;
            }
            failReason = '正文为空';
          }
        } else {
          failReason = errMatch ? errMatch[1] :
            (status > 0 ? `HTTP ${status}` : '结果文本无 STATUS 行');
        }
      }
    } catch (e) {
      failReason = (e as Error).message;
    } finally {
      try {
        fs.unlinkSync(tmpPath);
      } catch (e2) {
        // 临时文件不在/删不掉都不阻塞
      }
    }
    this.lastPlaylistUtls403 = failReason.indexOf('403') >= 0;
    logWarn(`清单（uTLS）：未取到正文（${failReason}），回落现行清单链: ${redactUrlForLog(playlistUrl)}`);
    return '';
  }

  /** r608：前置链全 403 且浏览器链取到正文时记路线记忆（见字段注） */
  private notePlaylistBrowserOnly(host: string, preChainAll403: boolean,
    memHit: boolean = false): void {
    // r611：记忆命中且浏览器链再次成功——刷新记账时刻。旧口径只在
    // 首次记账起算 30 分钟，持续命中也到期重走一轮四级试错
    if (memHit && host.length > 0) {
      BrowserGateHosts.notePlaylistRoute(host);
      return;
    }
    if (preChainAll403 && host.length > 0) {
      BrowserGateHosts.notePlaylistRoute(host);
      logInfo(`清单：host ${host} 前置链路线记忆已记（前置全 403/浏览器链成功，30 分钟内跳过前置试错）`);
    }
  }

  private async fetchPlaylistText(playlistUrl: string, task: DownloadTaskInfo): Promise<string> {
    // r534：已打标任务的清单（主清单/变体/刷新都经本漏斗）先试 uTLS
    // 直拉，成功即用；失败（fetchPlaylistViaUtls 内部已打回落行）立即
    // 落回下面现行链一字不改。未打标任务不进这一级，链路与从前一致。
    // r607：复核中的落盘标任务同样 uTLS 前置——它有落盘探针配方
    // （P7=200 实证）却因标记未转正不进本级，清单每轮白走 Aria2
    // 403→原生→原生+会话头 403→宿主链（11:13:51–55 实证，约 4s；
    // 切网轮 Aria2 握手卡死时 20s+）。uTLS 失败仍落回现行链，
    // r555 复核（第一批直通证伪/转正）口径不变
    const plHost608: string = BrowserGateHosts.hostOf(playlistUrl);
    const browserOnlyAt: number = BrowserGateHosts.playlistRouteAt(plHost608);
    const playlistMemHit: boolean = browserOnlyAt > 0 && Date.now() - browserOnlyAt < 1800000;
    if (playlistMemHit) {
      logInfo(`清单：host ${plHost608} 前置链路线记忆命中（uTLS/Aria2/原生此前全 403、浏览器链取到过），跳过前置试错直达浏览器链`);
    }
    let preChain403: boolean = true;
    if (!playlistMemHit &&
      (this.browserOnlyTasks.has(task.id) || this.restoredMarkTasks.has(task.id))) {
      const utlsText: string = await this.fetchPlaylistViaUtls(playlistUrl, task);
      if (utlsText.trim().length > 0) {
        return utlsText;
      }
      preChain403 = this.lastPlaylistUtls403;
    }
    // r539：host 标记任务跳过 Aria2/原生/原生+会话头三级（该 host 已被
    // 实证只认浏览器门，三级必 403/空正文、白等一轮）与 uTLS 前置
    //（未热身必 403），直接进下面的浏览器上下文链；lastError 以
    // 「正文为空」占位，让既有的进链门原样放行，分流/记账口径不变。
    const hostGateSkip: boolean = playlistMemHit ||
      (this.hostGateTasks.has(task.id) && !this.browserOnlyTasks.has(task.id));
    const headers: Record<string, string> = this.headersFor(task, playlistUrl);
    if (!hostGateSkip && this.aria2TlsCooling(playlistUrl)) {
      // r605：同主机 Aria2 TLS 熔断期内跳过本级（见 aria2TlsCooldownUntil 注）
      logInfo(`清单跳过 Aria2 级（主机 ${BrowserGateHosts.hostOf(playlistUrl)} TLS 熔断中），直接改试原生`);
    } else if (!hostGateSkip) {
      // r247：先试 Aria2（实测能过 CDN 的传输；失败就落回原有链路，不改下面任何逻辑）。
      try {
        const aria2Text: string = await this.fetchPlaylistViaAria2(playlistUrl, headers, task);
        if (aria2Text.trim().length > 0) {
          // r555：普通路线在该 host 出活——待重验 host 标证伪删除
          BrowserGateHosts.dropPendingByUrl(playlistUrl);
          return aria2Text;
        }
        preChain403 = false;
        logWarn('清单 Aria2 返回空正文，改试原生');
      } catch (e) {
        if ((e as Error).message.indexOf('403') < 0) {
          preChain403 = false;
        }
        // r605：握手层失败记熔断，后续清单/分片不再陪等
        this.noteAria2TlsFailure(playlistUrl, (e as Error).message);
        logWarn(`清单 Aria2 拉取失败，改试原生: ${(e as Error).message}`);
      }
    }
    let lastError: Error = new Error('清单正文为空');
    if (!hostGateSkip) {
      try {
        const nativeText: string = await HttpClient.fetchText(playlistUrl, headers);
        if (nativeText.trim().length > 0) {
          // r555：同 Aria2 级——普通路线出活证伪待重验标
          BrowserGateHosts.dropPendingByUrl(playlistUrl);
          return nativeText;
        }
        lastError = new Error('清单正文为空（原生返回空正文）');
        logWarn('清单原生返回空正文，改走浏览器上下文');
      } catch (e) {
        lastError = HttpClient.normalizeError(e as Object);
      }
      // r514：进浏览器上下文链之前再插一级「原生+会话头」（实时会话 Cookie +
      // 浏览器 UA）。这一级拿到正文，任务就不再依赖 WebView（应用后台也能下）。
      // 成败都更新 lastError，后面的门控（403/空正文才进浏览器链）口径不变。
      try {
        const sessionText: string = await this.fetchPlaylistViaSessionNative(playlistUrl, task);
        if (sessionText.trim().length > 0) {
          // r555：同 Aria2 级——普通路线出活证伪待重验标
          BrowserGateHosts.dropPendingByUrl(playlistUrl);
          return sessionText;
        }
        lastError = new Error('清单正文为空（原生+会话头返回空正文）');
        logWarn('清单原生+会话头返回空正文，改走浏览器上下文');
      } catch (e) {
        lastError = HttpClient.normalizeError(e as Object);
        logWarn(`清单原生+会话头失败: ${lastError.message}`);
      }
    }
    if (!hostGateSkip && !HlsDownloader.is403(lastError)) {
      preChain403 = false;
    }
    // 原生被 CDN 按 TLS 指纹 403、或只回空正文：改走浏览器（浏览器指纹 + Cookie）。
    if (hostGateSkip || HlsDownloader.is403(lastError) || lastError.message.indexOf('正文为空') >= 0) {
      const referer: string = headers['Referer'] ?? task.referer ?? '';
      // r519：先分流——人在前台但浏览器页不在（回了首页/切了页签，BrowserLite
      // 已弹出、其取流 Web/主 Web/CDP 目标全随之销毁）时整段走宿主链
      // （fetchPlaylistViaHostChain）；人在浏览器页、或应用真在后台时，走下面
      // 原链逐字不变（真后台仍以 WEBVIEW_UNAVAILABLE 收尾、引擎按后台暂停、
      // 回前台自动续传）。判据用 probeAttached（控制器还连着 Web 组件才算
      // 「在」）而非引用非空：12:43 真机里控制器引用还在、组件已分离，
      // 整链先白等 12 秒再逐级误报「应用在后台」而死。
      // r523：分流先看同步信号 isBrowserPagePresent（导航栈事实，MainTabs 的
      // BrowserDestination 在 onShown/onHidden/aboutToDisappear 里喂）——
      // 页面刚被弹出的瞬间探针仍可能回阳性（r522 真机：任务启动后 1 秒内
      // 回首页，分流误判浏览器页还在、整链掉进已销毁的浏览器页白等 30 秒）；
      // 信号已灭就不再探、直接走宿主链；信号还在时仍走探针判读（r519
      // 口径不变）。
      if (WebViewFetcher.isAppForeground() &&
        (!WebViewFetcher.isBrowserPagePresent() || !(await WebViewFetcher.probeAttached()))) {
        // r521：宿主被旁听会话占用时 fetchPlaylistViaHostChain 直接抛
        // ERR_HOST_BUSY 等待错误穿过本函数（不包成「未取到正文」失败），
        // 引擎据此不计失败、延后重跑；只有真取不到正文才落下面这行。
        const hostText: string = await this.fetchPlaylistViaHostChain(playlistUrl, task, headers, referer);
        if (hostText.trim().length > 0) {
          // r523 记账：本轮清单靠浏览器上下文取回（分片打标的证据门之一）
          this.browserContextPlaylistTasks.add(task.id);
          this.notePlaylistBrowserOnly(plHost608, preChain403 && !hostGateSkip, playlistMemHit);
          return hostText;
        }
        if (playlistMemHit) {
          BrowserGateHosts.dropPlaylistRoute(plHost608);
          logWarn(`清单：host ${plHost608} 前置链路线记忆失效（浏览器链未取到正文），已删账恢复全链`);
        }
        throw new Error(`清单正文未取到（原生最后错误：${lastError.message}；宿主链各级亦未取到正文）`);
      }
      try {
        const pageText: string = await this.fetchPlaylistViaBrowserPageChain(playlistUrl, task, headers, referer, lastError);
        this.notePlaylistBrowserOnly(plHost608, preChain403 && !hostGateSkip, playlistMemHit);
        return pageText;
      } catch (e) {
        const err: Error = HttpClient.normalizeError(e as Object);
        if (playlistMemHit) {
          BrowserGateHosts.dropPlaylistRoute(plHost608);
          logWarn(`清单：host ${plHost608} 前置链路线记忆失效（浏览器页链失败：${err.message}），已删账恢复全链`);
        }
        // r523：场景重评——浏览器页链以分离类错误（或导航取流超时）收场、
        // 且此刻复查确认浏览器页已不在（同步信号已灭或探针转阴）：不是
        // 链本身不行，是进链时页面刚被弹出、分流判据被陈旧探针骗过
        // （r522 真机正是此形：整轮失败烧掉一次自动重试，重试轮才走对
        // 宿主链）。本轮内直接改走宿主链，不等下一轮重试。宿主链的
        // ERR_HOST_BUSY 在下面直接 await、不经 catch，照 r521 口径穿过。
        const detachedLike: boolean = isWebViewUnavailableError(err.message) ||
          err.message.indexOf('导航取清单超时') >= 0;
        if (detachedLike && WebViewFetcher.isAppForeground() &&
          (!WebViewFetcher.isBrowserPagePresent() || !(await WebViewFetcher.probeAttached()))) {
          logWarn(`清单：浏览器页链失败且页面已分离（${err.message}），场景重评：本轮改走宿主链`);
          const hostText: string = await this.fetchPlaylistViaHostChain(playlistUrl, task, headers, referer);
          if (hostText.trim().length > 0) {
            this.browserContextPlaylistTasks.add(task.id);
            this.notePlaylistBrowserOnly(plHost608, preChain403 && !hostGateSkip, playlistMemHit);
            return hostText;
          }
          if (playlistMemHit) {
            BrowserGateHosts.dropPlaylistRoute(plHost608);
            logWarn(`清单：host ${plHost608} 前置链路线记忆失效（浏览器链未取到正文），已删账恢复全链`);
          }
          throw new Error(`清单正文未取到（原生最后错误：${lastError.message}；浏览器页已分离、宿主链各级亦未取到正文）`);
        }
        throw err;
      }
    }
    throw lastError;
  }

  /**
   * r523 抽出：清单的浏览器页链（原 fetchPlaylistText 后段逐字搬移，行为
   * 与错误口径不变）——等挂载 → CDP → WebView fetch（r536 前导航取流
   * 排在 CDP 之前，已整体摘除，见函数内 r536 注释）。任一级
   * 取到正文即给任务记 browserContextPlaylistTasks 账（分片打标的证据门，
   * 见 fetchSegmentAfterAria2 的 r523 注释）；全级失败抛原口径错误
   * （各级原错 / 正文为空 / 入参 lastError），由 fetchPlaylistText 决定
   * 是否做场景重评。
   */
  private async fetchPlaylistViaBrowserPageChain(playlistUrl: string, task: DownloadTaskInfo,
    headers: Record<string, string>, referer: string, lastError: Error): Promise<string> {
    // r515：进浏览器上下文链前先等 WebView 重新挂载（回前台续传竞态）。
    await WebViewFetcher.waitUntilReady(HlsDownloader.WEBVIEW_REMOUNT_WAIT_MS);
    // r536：导航取流级（原 r236 的 NavWebFetcher 一级）已整体摘除——
    // r238 日志早已证明 CDN 对直接导航到 .m3u8 回 403（导航请求的
    // Sec-Fetch-Dest 与子资源请求对不上），此后多轮真机日志里它也从未
    // 成功过，只贡献 30 秒超时（r535 轮：37 秒启动耗时里 30 秒耗在它
    // 身上，随后 CDP/宿主链都是秒级取到）。本链自此为 等挂载 → CDP →
    // WebView fetch。NavWebFetcher 本体与取流 Web 挂载（BrowserLite 侧）
    // 保留未删，只是再无调用方，留待后续清理。
    // r239：再试 CDP——页面内 fetch 是子资源请求（CDN 放行），Network.getResponseBody
    // 在网络层读正文，CORS 拦不住（导航已死：r238 日志 CDN 对导航直接 403）。
    if (CdpFetcher.isAvailable()) {
      logWarn(`清单改走 CDP: ${redactUrlForLog(playlistUrl)}`);
      try {
        const cdpText: string = await CdpFetcher.fetchText(playlistUrl, referer);
        if (cdpText.trim().length > 0) {
          this.browserContextPlaylistTasks.add(task.id);
          return cdpText;
        }
        logWarn('清单 CDP 返回空正文，改试 WebView fetch');
      } catch (err) {
        logWarn(`清单 CDP 也失败，改试 WebView fetch: ${(err as Error).message}`);
      }
    }
    // 退回 WebView fetch：清单的 CORS 头时有时无，碰运气。
    if (WebViewFetcher.hasWebController()) {
      const webText: string = await WebViewFetcher.fetchText(playlistUrl, headers);
      if (webText.trim().length > 0) {
        this.browserContextPlaylistTasks.add(task.id);
        return webText;
      }
      throw new Error('清单正文为空（浏览器上下文各通道均未取到正文）');
    }
    throw lastError;
  }

  /**
   * r519：清单宿主链——用户停在首页（浏览器页已弹出销毁）时，fetchPlaylistText
   * 的浏览器环节改在根层常驻宿主（r518 的 SniffHost）上跑：
   * 宿主 CDP → 宿主 fetch（r536 前排最后还有宿主导航取正文一级，已摘除，
   * 见函数内 r536 注释）。
   * CDP/fetch 两级在来源页上下文里取（与抓取时浏览器页 fetch 拉到变体正文
   * 的条件一致）。判读标准与 r513 一致：任一级返回空正文不算成功、继续下一级；
   * 全级走完仍无正文返回 ''，由调用方抛真实错误（不误报后台、不按后台暂停）。
   * 宿主占用规则：旁听会话进行中时宿主归会话（宿主页是播放器页），本链整段
   * 让行——r521 起抛 ERR_HOST_BUSY 等待错误（不再返回 ''），由引擎改判
   * 等待、不计失败；无会话时本链用完在 finally 里置空宿主页，不留隐藏
   * 播放器偷播。
   */
  private async fetchPlaylistViaHostChain(playlistUrl: string, task: DownloadTaskInfo,
    headers: Record<string, string>, referer: string): Promise<string> {
    if (CdpPassiveSniffer.hasActiveSession()) {
      logWarn('清单（宿主）：旁听会话进行中，宿主被占用，清单宿主链本轮让行');
      // r521：让行 ≠ 各级都没取到正文——抛带 ERR_HOST_BUSY 前缀的可区分
      // 错误，上层据此改判等待（不计失败、延后重试）；混在 '' 里返回会被
      // fetchPlaylistText 包成普通「未取到正文」失败、烧掉等待方的自动
      // 重试次数（r520 真机实证）。下方 finally 的置空判断认会话存在、
      // 不会误关宿主页，抛错穿过去是安全的。
      throw new Error(`${ERR_HOST_BUSY}: 旁听会话进行中，宿主被占用，清单宿主链让行等待`);
    }
    if (!SniffHost.hasController()) {
      logWarn('清单（宿主）：宿主 Web 未挂载，清单宿主链无从执行');
      return '';
    }
    logInfo(`清单（宿主）：浏览器页不在，改走宿主链: ${playlistUrl.substring(0, 120)}`);
    try {
      // CDP/fetch 两级要页面上下文：先把任务来源页载入宿主（已在同一页则复用）
      const pageUrl: string = task.referer ?? '';
      if (pageUrl.length > 0) {
        const loaded: boolean = await SniffHost.loadPageEarly(pageUrl);
        if (!loaded) {
          logWarn('清单（宿主）：来源页载入失败，仍继续试 CDP/fetch 两级');
        }
      } else {
        logWarn('清单（宿主）：任务无来源页，CDP/fetch 两级无从执行，宿主链无正文可取');
      }
      // r607：路线记忆——该 host 宿主 CDP 已实证 403 且 fetch 取到过
      // 正文（30 分钟内）跳过 CDP 级直达 fetch
      const plHost: string = BrowserGateHosts.hostOf(playlistUrl);
      const fetchOnlyAt: number = BrowserGateHosts.playlistFetchRouteAt(plHost);
      const skipHostCdp: boolean = fetchOnlyAt > 0 && Date.now() - fetchOnlyAt < 1800000;
      if (skipHostCdp) {
        logInfo(`清单（宿主）：host ${plHost} 路线记忆命中（CDP 此前 403、fetch 取到过），跳过 CDP 级直达 fetch`);
      }
      let hostCdp403: boolean = false;
      if (pageUrl.length > 0 && !skipHostCdp && CdpFetcher.isHostAvailable()) {
        try {
          const cdpText: string = await CdpFetcher.fetchTextViaHost(playlistUrl, referer);
          if (cdpText.trim().length > 0) {
            logInfo(`清单（宿主）：CDP 取到正文（${cdpText.length} 字符）`);
            return cdpText;
          }
          logWarn('清单（宿主）：CDP 返回空正文，改试宿主 fetch');
        } catch (e) {
          hostCdp403 = (e as Error).message.indexOf('403') >= 0;
          logWarn(`清单（宿主）：CDP 失败，改试宿主 fetch: ${(e as Error).message}`);
        }
      }
      if (pageUrl.length > 0) {
        try {
          const webText: string = await WebViewFetcher.fetchTextViaHost(playlistUrl, headers);
          if (webText.trim().length > 0) {
            logInfo(`清单（宿主）：fetch 取到正文（${webText.length} 字符）`);
            if (skipHostCdp && plHost.length > 0) {
              // r612：命中且 fetch 再次成功刷新记账时刻（同 r611 口径）
              BrowserGateHosts.notePlaylistFetchRoute(plHost);
            } else if (hostCdp403 && plHost.length > 0) {
              BrowserGateHosts.notePlaylistFetchRoute(plHost);
              logInfo(`清单（宿主）：host ${plHost} 路线记忆已记（CDP 403/fetch 成功，30 分钟内跳过 CDP 级）`);
            }
            return webText;
          }
          if (skipHostCdp) {
            BrowserGateHosts.dropPlaylistFetchRoute(plHost);
            logWarn(`清单（宿主）：host ${plHost} 路线记忆失效（fetch 未取到正文），已删账恢复全链`);
          }
          logWarn('清单（宿主）：fetch 返回空正文，宿主链各级均未取到正文');
        } catch (e) {
          if (skipHostCdp) {
            BrowserGateHosts.dropPlaylistFetchRoute(plHost);
            logWarn(`清单（宿主）：host ${plHost} 路线记忆失效（fetch 失败），已删账恢复全链`);
          }
          logWarn(`清单（宿主）：fetch 失败，宿主链各级均未取到正文: ${(e as Error).message}`);
        }
      }
      // r536：宿主导航取正文级（SniffHost.fetchTextViaNav）已随浏览器页链
      // 的导航取流一并摘除——与 NavWebFetcher 逐项同款的手法、同样的
      // 导航 403 与 30 秒超时问题，且排在 CDP/fetch 之后从未轮到它成功
      // 过。本链自此为 宿主 CDP → 宿主 fetch 两级；fetchTextViaNav
      // 本体保留未删、已无调用方，留待后续清理。
      return '';
    } finally {
      // 用完释放宿主（无旁听会话时）：别留一个载着视频页的隐藏 Web 在那儿
      // 自动播。会话若已建起（引擎串行，正常不会）则归会话收尾管，这里不碰。
      if (!CdpPassiveSniffer.hasActiveSession()) {
        SniffHost.blank('清单宿主链结束');
      }
    }
  }

  /** 拉取一个 m3u8 清单（先取正文，再解析） */
  private async parsePlaylist(playlistUrl: string, task: DownloadTaskInfo,
    depth: number = 0, visited: string[] = []): Promise<HlsPlaylist> {
    const text: string = await this.fetchPlaylistText(playlistUrl, task);
    return await this.parsePlaylistContent(text, playlistUrl, task, depth, visited);
  }

  /**
   * r154（1DM 的做法）：重新拉一次清单，拿新签名的分片地址。
   * 用任务存的会话（Cookie/Referer/UA）去拉 task.url（当初的清单地址），原生先拉、403 走 WebView。
   * 成功返回新清单 + 正文；失败返回 null（调用方退回旧清单，不因此多失败一次）。
   * 采用新清单时由调用方把正文和指纹写回任务并落库。
   */
  private async refreshPlaylist(task: DownloadTaskInfo): Promise<RefreshedPlaylist | null> {
    let text: string;
    try {
      text = await this.fetchPlaylistText(task.url, task);
    } catch (e) {
      logWarn(`重新拉清单失败: ${(e as Error).message}`);
      return null;
    }
    let fresh: HlsPlaylist;
    try {
      fresh = await this.parsePlaylistContent(text, task.url, task);
    } catch (e) {
      logWarn(`新清单解析失败: ${(e as Error).message}`);
      return null;
    }
    if (fresh.segments.length === 0) {
      logWarn('新清单里没有分片，放弃刷新');
      return null;
    }
    return { playlist: fresh, text: text };
  }

  /** 解析 m3u8 正文：主播放列表自动选最高码率变体；媒体播放列表解析分片 */
  private async parsePlaylistContent(text: string, baseUrl: string,
    task: DownloadTaskInfo, depth: number = 0,
    visited: string[] = []): Promise<HlsPlaylist> {
    if (depth > 5) {
      throw new Error('主播放列表嵌套过深（超过 5 层），疑似循环引用');
    }
    if (visited.indexOf(baseUrl) >= 0) {
      throw new Error('主播放列表循环引用，已停止解析');
    }
    const body: string = (text ?? '').trimStart();
    if (body.length === 0) {
      throw new Error('播放列表为空');
    }
    // CDN 拦截时经常返回一个 HTML 错误页（状态码还是 200），这里要认出来，别当 m3u8 解析
    if (!body.startsWith('#EXTM3U')) {
      const head: string = body.substring(0, 40).replace(/\s+/g, ' ');
      throw new Error(`清单不是 m3u8 格式（可能被 CDN 拦截，返回内容开头：${head}）`);
    }
    // #EXT-X-MAP 不再直接抛错：那是 fMP4 的初始化分片，parseMediaPlaylist 会解析出来、先写文件头。
    // 媒体分片的 #EXT-X-BYTERANGE 仍不支持，在 parseMediaPlaylist 里按行判（MAP 行里的 BYTERANGE 不算）。
    // 主播放列表：按 BANDWIDTH 选最高码率的变体
    if (body.includes('#EXT-X-STREAM-INF')) {
      const pick: VariantPick | null = HlsDownloader.pickVariant(body, baseUrl,
        task.qualityKey ?? '', task.qualityBandwidth ?? 0);
      if (!pick) {
        throw new Error('主播放列表中没有可用的变体流');
      }
      logInfo(`主播放列表，选用变体: ${redactUrlForLog(pick.url)} bandwidth=${pick.bandwidth} height=${pick.height} qualityKey=${task.qualityKey ?? ''} qualityBandwidth=${task.qualityBandwidth ?? 0}`);
      const playlist: HlsPlaylist = await this.parsePlaylist(pick.url, task,
        depth + 1, visited.concat([baseUrl]));
      // r614：变体带 AUDIO 组 = 分离音轨（视频流本身无声）。在主清单
      // EXT-X-MEDIA 里按 GROUP-ID 选音轨（DEFAULT=YES 优先、其次
      // AUTOSELECT=YES、再取组内第一条带 URI 的）；选不到带 URI 的
      // 音轨时明确打警告——成品将无声，不能静默冒充完整。
      if (pick.audioGroup.length > 0) {
        const audio: VariantPick | null =
          HlsDownloader.pickAudioTrack(body, baseUrl, pick.audioGroup);
        if (audio) {
          playlist.audioUrl = audio.url;
          playlist.audioName = audio.audioGroup;
          logInfo(`独立音轨：EXT-X-MEDIA 组 ${pick.audioGroup} 选用「${audio.audioGroup}」清单 ${redactUrlForLog(audio.url)}，视频下完后拉音轨合并`);
        } else {
          logWarn(`独立音轨：变体声明 AUDIO 组 ${pick.audioGroup}，但主清单无带 URI 的 TYPE=AUDIO 条目，成品可能无声`);
        }
      }
      return playlist;
    }
    return HlsDownloader.parseMediaPlaylist(body, baseUrl);
  }

  /** 解析 EXT-X-* 属性表（值可带引号、引号内可含逗号） */
  private static collectVariants(text: string, baseUrl: string): VariantPick[] {
    const variants: VariantPick[] = [];
    const lines: string[] = text.split(/\r?\n/);
    for (let i: number = 0; i < lines.length; i++) {
      const line: string = lines[i].trim();
      if (!line.startsWith('#EXT-X-STREAM-INF:')) {
        continue;
      }
      const attrs: Map<string, string> = HlsDownloader.parseHlsAttrs(
        line.substring('#EXT-X-STREAM-INF:'.length));
      // r785：优先 AVERAGE-BANDWIDTH（真实平均码率），BANDWIDTH 是峰值，
      // 按峰值估大小可高估数倍（候选217.9MB vs 实际69.9MB）
      const parsedAverage: number = parseInt(attrs.get('AVERAGE-BANDWIDTH') ?? '', 10);
      const parsedBandwidth: number = parseInt(attrs.get('BANDWIDTH') ?? '', 10);
      const bandwidth: number = Number.isFinite(parsedAverage) && parsedAverage > 0 ?
        parsedAverage
        : (Number.isFinite(parsedBandwidth) && parsedBandwidth > 0 ? parsedBandwidth : 0);
      const resolution: string = attrs.get('RESOLUTION') ?? '';
      const resMatch: RegExpMatchArray | null = resolution.match(/^(\d+)[xX](\d+)$/);
      let width: number = 0;
      let height: number = 0;
      if (resMatch !== null) {
        width = parseInt(resMatch[1], 10);
        height = parseInt(resMatch[2], 10);
      }
      const codecs: string = attrs.get('CODECS') ?? '';
      const audioGroup: string = attrs.get('AUDIO') ?? '';
      let effectiveBandwidth: number = bandwidth;
      if (audioGroup.length > 0 && /ac-3|ec-3/i.test(codecs)) {
        effectiveBandwidth = Math.floor(bandwidth * 0.9);
      }
      let uri: string = '';
      for (let j: number = i + 1; j < lines.length; j++) {
        const cand: string = lines[j].trim();
        if (cand.length === 0) {
          continue;
        }
        if (cand.startsWith('#EXT-X-STREAM-INF:')) {
          break;
        }
        if (cand.startsWith('#')) {
          continue;
        }
        uri = cand;
        i = j;
        break;
      }
      if (uri.length === 0) {
        continue;
      }
      variants.push({
        url: resolveUrl(baseUrl, uri),
        audioGroup: audioGroup,
        bandwidth: bandwidth,
        height: height,
        width: width,
        codecs: codecs,
        effectiveBandwidth: effectiveBandwidth
      });
    }
    return variants;
  }

  /**
   * 列出主播放列表全部画质选项（去重后按码率降序）。
   * 非 m3u8 正文抛错；媒体播放列表（无变体）返回空数组。
   */
  static listQualities(text: string, baseUrl: string): HlsQualityOption[] {
    const body: string = text.trimStart();
    if (!body.startsWith('#EXTM3U')) {
      throw new Error('清单不是 m3u8 格式（可能被 CDN 拦截）');
    }
    const options: HlsQualityOption[] = [];
    if (body.indexOf('#EXT-X-STREAM-INF:') < 0) {
      return options;
    }
    const variants: VariantPick[] = HlsDownloader.collectVariants(body, baseUrl);
    const seen: Set<string> = new Set<string>();
    for (const variant of variants) {
      const key: string = HlsDownloader.stripUriQuery(variant.url);
      const dedupeKey: string = `${key}\n${variant.bandwidth}\n${variant.height}`;
      if (seen.has(dedupeKey)) {
        continue;
      }
      seen.add(dedupeKey);
      const option: HlsQualityOption = new HlsQualityOption();
      option.key = key;
      option.bandwidth = variant.bandwidth;
      option.width = variant.width;
      option.height = variant.height;
      option.codecs = variant.codecs;
      option.audioGroup = variant.audioGroup;
      options.push(option);
    }
    options.sort((a: HlsQualityOption, b: HlsQualityOption) => b.bandwidth - a.bandwidth);
    return options;
  }

  private static parseHlsAttrs(line: string): Map<string, string> {
    const attrs: Map<string, string> = new Map<string, string>();
    const re: RegExp = /([A-Z0-9-]+)=("[^"]*"|[^,]*)/g;
    let m: RegExpExecArray | null = re.exec(line);
    while (m !== null) {
      let v: string = m[2];
      if (v.startsWith('"') && v.endsWith('"') && v.length >= 2) {
        v = v.substring(1, v.length - 1);
      }
      attrs.set(m[1], v);
      m = re.exec(line);
    }
    return attrs;
  }

  /** r751：按画质偏好选变体：qualityKey 精确匹配优先，其次
   * qualityBandwidth 上限内最高有效码率，最后全局最高有效码率。 */
  private static pickVariant(text: string, baseUrl: string,
    qualityKey: string, qualityBandwidth: number): VariantPick | null {
    const variants: VariantPick[] = HlsDownloader.collectVariants(text, baseUrl);
    if (variants.length === 0) {
      return null;
    }
    const better = (a: VariantPick, b: VariantPick): boolean => {
      if (a.effectiveBandwidth !== b.effectiveBandwidth) {
        return a.effectiveBandwidth > b.effectiveBandwidth;
      }
      if (a.bandwidth !== b.bandwidth) {
        return a.bandwidth > b.bandwidth;
      }
      return a.height > b.height;
    };
    if (qualityKey.length > 0) {
      let exact: VariantPick | null = null;
      for (const v of variants) {
        if (HlsDownloader.stripUriQuery(v.url) === qualityKey &&
          (exact === null || better(v, exact))) {
          exact = v;
        }
      }
      if (exact !== null) {
        return exact;
      }
    }
    if (qualityBandwidth > 0) {
      let capped: VariantPick | null = null;
      for (const v of variants) {
        if (v.bandwidth > 0 && v.bandwidth <= qualityBandwidth &&
          (capped === null || better(v, capped))) {
          capped = v;
        }
      }
      if (capped !== null) {
        return capped;
      }
    }
    let best: VariantPick = variants[0];
    for (const v of variants) {
      if (better(v, best)) {
        best = v;
      }
    }
    return best;
  }

  /**
   * r614：在主清单 EXT-X-MEDIA 中为 AUDIO 组选音轨。只认 TYPE=AUDIO、
   * GROUP-ID 匹配、带 URI 的条目；DEFAULT=YES 优先，其次
   * AUTOSELECT=YES，再取组内第一条。返回 url=音轨清单地址、
   * audioGroup=展示名（NAME + LANGUAGE）。选不到返回 null。
   */
  private static pickAudioTrack(text: string, baseUrl: string,
    groupId: string): VariantPick | null {
    const lines: string[] = text.split('\n').map((l: string) => l.trim());
    let first: VariantPick | null = null;
    let autoselect: VariantPick | null = null;
    for (const line of lines) {
      // 注意 EXT-X-MEDIA-SEQUENCE 也以此开头，须带冒号判
      if (!line.startsWith('#EXT-X-MEDIA:')) {
        continue;
      }
      const attrs: Map<string, string> = HlsDownloader.parseHlsAttrs(line);
      if (attrs.get('TYPE') !== 'AUDIO' || attrs.get('GROUP-ID') !== groupId) {
        continue;
      }
      const uri: string = attrs.get('URI') ?? '';
      if (uri.length === 0) {
        continue;
      }
      const name: string = attrs.get('NAME') ?? '';
      const lang: string = attrs.get('LANGUAGE') ?? '';
      const label: string = lang.length > 0 && name.length > 0 ?
        `${name} (${lang})` : (name.length > 0 ? name : lang);
      const cand: VariantPick = { url: resolveUrl(baseUrl, uri), audioGroup: label, bandwidth: 0, height: 0, width: 0, codecs: '', effectiveBandwidth: 0 };
      if (attrs.get('DEFAULT') === 'YES') {
        return cand;
      }
      if (autoselect === null && attrs.get('AUTOSELECT') === 'YES') {
        autoselect = cand;
      }
      if (first === null) {
        first = cand;
      }
    }
    return autoselect ?? first;
  }

  /** 解析媒体播放列表：分片 URI、时长、密钥（#EXT-X-KEY）、fMP4 初始化分片（#EXT-X-MAP） */
  private static parseMediaPlaylist(text: string, baseUrl: string): HlsPlaylist {
    const lines: string[] = text.split('\n').map((l: string) => l.trim());
    const segments: HlsSegment[] = [];
    let initUri = '';
    let initByteRange = '';
    let duration = 0;
    let keyUri = '';
    let keyIv = '';
    let keyMethod = '';
    let unsupportedKeyError = '';
    let mediaSequence = 0;
    let index = 0;
    // r186 M-32：#EXT-X-BYTERANGE 是“下一分片的字节区间”，@o 省略时从上一分片结尾接着算
    let pendingByteRange = '';
    let nextByteOffset = 0;
    let prevSegUri = '';
    let prevSegWasRange = false;
    for (const line of lines) {
      if (line.startsWith('#EXT-X-MAP')) {
        const uriMatch: RegExpExecArray | null = /URI="([^"]+)"/.exec(line);
        const rangeMatch: RegExpExecArray | null = /BYTERANGE="([^"]+)"/.exec(line);
        const newInitUri: string = uriMatch ? resolveUrl(baseUrl, uriMatch[1]) : '';
        const newInitRange: string = rangeMatch ? rangeMatch[1] : '';
        if (newInitRange.length > 0 && parseByteRangeSpec(newInitRange) === null) {
          throw new Error(`初始化分片 BYTERANGE 非法:${newInitRange}`);
        }
        if (initUri.length === 0 && segments.length > 0) {
          throw new Error('暂不支持首个 EXT-X-MAP 出现在媒体分片之后的 HLS 流');
        }
        if (initUri.length > 0 &&
          (HlsDownloader.stripUriQuery(newInitUri) !== HlsDownloader.stripUriQuery(initUri) ||
            newInitRange !== initByteRange)) {
          throw new Error('暂不支持清单中途更换初始化分片（多 EXT-X-MAP）的 HLS 流');
        }
        if (newInitUri.length > 0) {
          initUri = newInitUri;
          initByteRange = newInitRange;
        }
      } else if (line.startsWith('#EXT-X-BYTERANGE')) {
        const m: RegExpExecArray | null = /^#EXT-X-BYTERANGE:(\d+)(?:@(\d+))?$/.exec(line);
        if (!m) {
          throw new Error(`#EXT-X-BYTERANGE 格式非法: ${line}`);
        }
        const len: number = Number(m[1]);
        if (!Number.isSafeInteger(len) || len <= 0) {
          throw new Error(`#EXT-X-BYTERANGE 非法: ${line}`);
        }
        let off: number;
        if (m[2] !== undefined) {
          off = Number(m[2]);
          if (!Number.isSafeInteger(off) || off < 0) {
            throw new Error(`#EXT-X-BYTERANGE 非法: ${line}`);
          }
        } else {
          // 省略偏移只能沿用同资源前一区间分片的结束位置，下一行 URI
          // 尚未知，先记待定标记，落分片时核对同 URI。
          off = -1;
        }
        pendingByteRange = `${len}@${off}`;
      } else if (line.startsWith('#EXT-X-MEDIA-SEQUENCE')) {
        const m: RegExpExecArray | null = /#EXT-X-MEDIA-SEQUENCE:(\d+)/.exec(line);
        if (m) {
          mediaSequence = parseInt(m[1], 10);
        }
      } else if (line.startsWith('#EXT-X-KEY')) {
        const methodMatch: RegExpExecArray | null = /METHOD=([^,]+)/.exec(line);
        const method: string = methodMatch ? methodMatch[1].trim() : '';
        if (method === 'NONE') {
          keyUri = '';
          keyIv = '';
          keyMethod = '';
          unsupportedKeyError = '';
        } else if (method === 'AES-128' || method === 'AES-256' || method === 'SAMPLE-AES' || method === 'SAMPLE-AES-CTR') {
          // KEYFORMAT 非 identity 是 DRM 密钥系统（FairPlay/Widevine/PlayReady），
          // 密钥 URI 不是可直接拉取的对称密钥，明确报错不误拉
          const formatMatch: RegExpExecArray | null = /KEYFORMAT="([^"]+)"/.exec(line);
          const keyFormat: string = formatMatch ? formatMatch[1].trim() : '';
          if (keyFormat.length > 0 && keyFormat !== 'identity') {
            // 同一分片可并列多种 KEYFORMAT，先记下，若随后有 identity
            // 声明覆盖则可下；到分片行仍无受支持密钥才报错
            unsupportedKeyError = `该 HLS 流使用 DRM 密钥系统 ${keyFormat}（${method}），` +
              '密钥需经授权服务器下发，暂不支持下载';
            keyUri = '';
            keyIv = '';
            keyMethod = '';
          } else {
          // r186 M-31：AES-256 与 AES-128 同格式（密钥地址 + 可选 IV），密钥长度决定算法
          // r188 M-31：SAMPLE-AES 同样是密钥地址 + 可选 IV，但解密走按样本 CTR（decryptSampleAesSegment）
          const uriMatch: RegExpExecArray | null = /URI="([^"]+)"/.exec(line);
          keyUri = uriMatch ? resolveUrl(baseUrl, uriMatch[1]) : '';
          if (keyUri.length === 0) {
            throw new Error(`${method} 加密但缺少密钥地址（KEY URI）`);
          }
          if (!keyUri.startsWith('http://') && !keyUri.startsWith('https://') &&
            !keyUri.startsWith('data:')) {
            throw new Error(`${method} 密钥地址不是可拉取的 http(s) 地址` +
              `（${keyUri.split(':')[0]}:…），多为 DRM 密钥系统，暂不支持下载`);
          }
          const ivMatch: RegExpExecArray | null = /IV=0[xX]([0-9a-fA-F]+)/.exec(line);
          keyIv = ivMatch ? ivMatch[1] : '';
          keyMethod = method;
          unsupportedKeyError = '';
          }
        } else {
          throw new Error(`暂不支持 ${method.length > 0 ? method : '未知'} 加密的 HLS 流（仅支持 AES-128 / AES-256 / SAMPLE-AES / SAMPLE-AES-CTR / 不加密）`);
        }
      } else if (line.startsWith('#EXTINF')) {
        const m: RegExpExecArray | null = /#EXTINF:([\d.]+)/.exec(line);
        duration = m ? parseFloat(m[1]) : 0;
      } else if (line.length > 0 && !line.startsWith('#')) {
        if (unsupportedKeyError.length > 0) {
          throw new Error(unsupportedKeyError);
        }
        const seg: HlsSegment = new HlsSegment();
        seg.uri = resolveUrl(baseUrl, line);
        seg.duration = duration;
        seg.keyUri = keyUri;
        seg.keyIv = keyIv;
        seg.keyMethod = keyMethod;
        seg.index = index;
        // r186 M-32：本分片的字节区间（没有就是整文件）
        if (pendingByteRange.length > 0) {
          const specParts: string[] = pendingByteRange.split('@');
          if (specParts[1] === '-1') {
            if (!prevSegWasRange || prevSegUri !== seg.uri) {
              throw new Error('#EXT-X-BYTERANGE 省略偏移但前一分片不是同资源的区间分片，无法推导偏移');
            }
            seg.byteRange = `${specParts[0]}@${nextByteOffset}`;
          } else {
            seg.byteRange = pendingByteRange;
          }
          const resolved: ByteRangeSpec | null = parseByteRangeSpec(seg.byteRange);
          nextByteOffset = resolved ? resolved.start + resolved.length : 0;
        }
        prevSegUri = seg.uri;
        prevSegWasRange = seg.byteRange.length > 0;
        pendingByteRange = '';
        segments.push(seg);
        index++;
        duration = 0;
      }
    }
    // 没有显式 IV 时，用“媒体序号 + 分片序号”作 16 字节大端 IV（HLS 规范默认值）
    for (let i = 0; i < segments.length; i++) {
      const seg: HlsSegment = segments[i];
      if (seg.keyUri.length > 0 && seg.keyIv.length === 0) {
        const seq: number = mediaSequence + seg.index;
        seg.keyIv = seq.toString(16).padStart(32, '0');
      }
    }
    return { segments: segments, initUri: initUri, initByteRange: initByteRange, audioUrl: '', audioName: '' };
  }

  /** 拉取 fMP4 初始化分片（#EXT-X-MAP），带 3 次重试；带 BYTERANGE 时按区间拉（必须是 206）。 */
  private async fetchInitSegment(uri: string, byteRange: string,
    task: DownloadTaskInfo): Promise<ArrayBuffer> {
    const headers: Record<string, string> = this.headersFor(task, uri);
    let lastError: Error | null = null;
    // r589：init 带 BYTERANGE 或本任务已熔断 → 跳过 Aria2 直接原生精确
    // Range（下方 fetchRange）；无区间 init 保持 r247 Aria2 首试。
    if (byteRange.length === 0 && !this.byteRangeAria2DeadTasks.has(task.id)) {
      try {
        return await this.fetchInitSegmentViaAria2(uri, byteRange, headers, task);
      } catch (e) {
        lastError = HttpClient.normalizeError(e as Object);
        if (HlsDownloader.isAria2RangeIncompatible(lastError.message)) {
          this.tripByteRangeBreaker(task, lastError.message);
        }
        logWarn(`初始化分片 Aria2 拉取失败，改试原生: ${lastError.message}`);
      }
    }
    for (let attempt = 0; attempt < MAX_RETRY; attempt++) {
      try {
        if (byteRange.length > 0) {
          const parts: string[] = byteRange.split('@');
          const len: number = parseInt(parts[0], 10);
          const off: number = parts.length > 1 ? parseInt(parts[1], 10) : 0;
          if (isNaN(len) || isNaN(off) || len <= 0 || off < 0) {
            throw new Error(`初始化分片 BYTERANGE 非法: ${byteRange}`);
          }
          return await HlsDownloader.fetchRangeExact(uri, off, off + len - 1, headers);
        }
        return await HttpClient.fetchArrayBuffer(uri, headers);
      } catch (e) {
        lastError = HttpClient.normalizeError(e as Object);
        logWarn(`初始化分片拉取失败（第 ${attempt + 1} 次）: ${lastError.message}`);
      }
    }
    // 原生三次都失败且是 403 或连接层失败：改走 WebView 拉
    if (lastError && (HlsDownloader.is403(lastError) || HttpClient.isConnectionError(lastError)) &&
      WebViewFetcher.hasWebController()) {
      // r515：先等 WebView 重新挂载（回前台续传竞态）。
      await WebViewFetcher.waitUntilReady(HlsDownloader.WEBVIEW_REMOUNT_WAIT_MS);
      // r229：先试 WebView“下载”（不走 CORS，初始化分片是二进制文件，fetch 会被 CORS 拦）
      try {
        logWarn(`初始化分片原生拉取失败（${lastError.message}），改走 WebView 下载: ${redactUrlForLog(uri)}`);
        const tmpPath: string = `${TempDirs.taskTempDir(task)}/.hls_init_${task.id}_${Date.now()}_${++HlsDownloader.fetchTmpSeq}.tmp`;
        try {
          await WebViewDownloader.download(uri, tmpPath);
          const stat: fs.Stat = fs.statSync(tmpPath);
          if (stat.size <= 0) {
            throw new Error('WebView 下载的初始化分片是空文件');
          }
          let initBuf: ArrayBuffer;
          if (byteRange.length > 0) {
            const parts: string[] = byteRange.split('@');
            const len: number = parseInt(parts[0], 10);
            const off: number = parts.length > 1 ? parseInt(parts[1], 10) : 0;
            if (isNaN(len) || isNaN(off) || len <= 0 || off < 0 || off + len > stat.size) {
              throw new Error(`初始化分片 BYTERANGE 非法或越界: ${byteRange}`);
            }
            const f: fs.File = fs.openSync(tmpPath, fs.OpenMode.READ_ONLY);
            try {
              initBuf = new ArrayBuffer(len);
              readFullyExact(f.fd, initBuf, len, off);
            } finally {
              fs.closeSync(f);
            }
          } else {
            const f: fs.File = fs.openSync(tmpPath, fs.OpenMode.READ_ONLY);
            try {
              initBuf = new ArrayBuffer(stat.size);
              readFullyExact(f.fd, initBuf);
            } finally {
              fs.closeSync(f);
            }
          }
          return initBuf;
        } finally {
          try {
            fs.unlinkSync(tmpPath);
          } catch (e) {
            // 忽略
          }
        }
      } catch (e) {
        lastError = HttpClient.normalizeError(e as Object);
        logWarn(`初始化分片 WebView 下载也失败，改试 CDP: ${lastError.message}`);
      }
      // r239：CDP（页面 fetch 是子资源请求，getResponseBody 在网络层读正文，CORS 拦不住）。
      if (CdpFetcher.isAvailable()) {
        try {
          logWarn(`初始化分片改走 CDP: ${redactUrlForLog(uri)}`);
          return await this.fetchInitSegmentViaCdp(uri, byteRange, task);
        } catch (e) {
          lastError = HttpClient.normalizeError(e as Object);
          logWarn(`初始化分片 CDP 也失败，改试 WebView fetch: ${lastError.message}`);
        }
      }
      try {
        logWarn(`初始化分片改走 WebView fetch: ${redactUrlForLog(uri)}`);
        return await HlsDownloader.fetchCheckedWebBuffer(
          undefined, uri, byteRange, headers, false);
      } catch (e) {
        lastError = HttpClient.normalizeError(e as Object);
      }
    }
    throw lastError ?? new Error('初始化分片拉取失败');
  }

  /** r239：经 CDP 拉初始化分片。带 BYTERANGE 时整文件拉下来再截该区间（和 WebView 下载路一样）。 */
  private async fetchInitSegmentViaCdp(uri: string, byteRange: string,
    task: DownloadTaskInfo): Promise<ArrayBuffer> {
    const headers: Record<string, string> = this.headersFor(task, uri);
    const referer: string = headers['Referer'] ?? task.referer ?? '';
    const buf: ArrayBuffer = await CdpFetcher.fetchArrayBuffer(uri, referer);
    if (byteRange.length === 0) {
      return buf;
    }
    const parts: string[] = byteRange.split('@');
    const len: number = parseInt(parts[0], 10);
    const off: number = parts.length > 1 ? parseInt(parts[1], 10) : 0;
    if (isNaN(len) || isNaN(off) || len <= 0 || off < 0 || off + len > buf.byteLength) {
      throw new Error(`初始化分片 BYTERANGE 非法或越界: ${byteRange}`);
    }
    return buf.slice(off, off + len);
  }

  /**
   * r229：经 WebView 的“下载”拉一个分片（浏览器 TLS 指纹 + Cookie，CDN 认浏览器才放行；
   * 下载不走 CORS，.ts 分片不再被“Failed to fetch”拦）。下到临时文件再读进内存。
   * 带 BYTERANGE 时整文件下下来再截该区间（罕见，接受重复下载的代价）。
   */
  /** r751：WebView/host fetch 统一拉取：BYTERANGE 校验回包长度，
   * 服务端忽略 Range 回整文件时截取区间；进度按有效字节记账，
   * 失败回滚已计入增量。task 为 undefined 时不记账（init 分片）。 */
  private static async fetchCheckedWebBuffer(
    task: DownloadTaskInfo | undefined, uri: string, byteRange: string,
    headers: Record<string, string>, viaHost: boolean,
    onBytes?: (task: DownloadTaskInfo) => void): Promise<ArrayBuffer> {
    const spec: ByteRangeSpec | null = byteRange.length > 0 ?
      parseByteRangeSpec(byteRange) : null;
    if (byteRange.length > 0 && spec === null) {
      throw new Error(`BYTERANGE 非法: ${byteRange}`);
    }
    const webHeaders: Record<string, string> = {};
    for (const k of Object.keys(headers)) {
      webHeaders[k] = headers[k];
    }
    if (spec !== null) {
      webHeaders['Range'] = `bytes=${spec.start}-${spec.start + spec.length - 1}`;
    }
    let lastReceived: number = 0;
    const reportBytes = (received: number): void => {
      if (!task) {
        return;
      }
      const effective: number = spec !== null ?
        Math.min(received, spec.length) : received;
      const delta: number = effective - lastReceived;
      if (delta > 0) {
        lastReceived = effective;
        task.downloadedSize += delta;
        if (onBytes) {
          onBytes(task);
        }
      }
    };
    try {
      let buf: ArrayBuffer = viaHost ?
        await WebViewFetcher.fetchArrayBufferViaHost(uri, webHeaders, reportBytes) :
        await WebViewFetcher.fetchArrayBuffer(uri, webHeaders, reportBytes);
      if (spec !== null) {
        if (buf.byteLength === spec.length) {
          // 区间回包，整段即所需
        } else if (buf.byteLength >= spec.start + spec.length) {
          buf = buf.slice(spec.start, spec.start + spec.length);
        } else {
          throw new Error(`BYTERANGE 回包长度不足：实际=${buf.byteLength}，需要=${spec.length}@${spec.start}`);
        }
      }
      if (task) {
        const adjust: number = buf.byteLength - lastReceived;
        if (adjust !== 0) {
          task.downloadedSize = Math.max(0, task.downloadedSize + adjust);
          lastReceived = buf.byteLength;
          if (onBytes) {
            onBytes(task);
          }
        }
      }
      return buf;
    } catch (e) {
      if (task && lastReceived > 0) {
        task.downloadedSize = Math.max(0, task.downloadedSize - lastReceived);
        lastReceived = 0;
        if (onBytes) {
          onBytes(task);
        }
      }
      throw e as Error;
    }
  }

  private async fetchSegmentViaWebViewDownload(task: DownloadTaskInfo, seg: HlsSegment,
    onBytes?: (task: DownloadTaskInfo) => void): Promise<ArrayBuffer> {
    if (!WebViewDownloader.available()) {
      throw new Error('WebView 未就绪');
    }
    // 临时文件：和任务文件同目录（不跨盘），文件名带分片序号防重名
    const tmpPath: string = `${TempDirs.taskTempDir(task)}/.hls_seg_${task.id}_${seg.index}_${Date.now()}_${++HlsDownloader.fetchTmpSeq}.tmp`;
    let lastReceived: number = 0;
    try {
      await WebViewDownloader.download(seg.uri, tmpPath, (received: number): void => {
        const delta: number = received - lastReceived;
        lastReceived = received;
        if (delta > 0) {
          task.downloadedSize += delta;
          if (onBytes) {
            onBytes(task);
          }
        }
      });
      const stat: fs.Stat = fs.statSync(tmpPath);
      if (stat.size <= 0) {
        throw new Error('WebView 下载的分片是空文件');
      }
      let buf: ArrayBuffer;
      if (seg.byteRange.length > 0) {
        const parts: string[] = seg.byteRange.split('@');
        const len: number = parseInt(parts[0], 10);
        const off: number = parts.length > 1 ? parseInt(parts[1], 10) : 0;
        if (isNaN(len) || isNaN(off) || len <= 0 || off < 0 || off + len > stat.size) {
          throw new Error(`分片 BYTERANGE 非法或越界: ${seg.byteRange}`);
        }
        const f: fs.File = fs.openSync(tmpPath, fs.OpenMode.READ_ONLY);
        try {
          buf = new ArrayBuffer(len);
          readFullyExact(f.fd, buf, len, off);
        } finally {
          fs.closeSync(f);
        }
      } else {
        const f: fs.File = fs.openSync(tmpPath, fs.OpenMode.READ_ONLY);
        try {
          buf = new ArrayBuffer(stat.size);
          readFullyExact(f.fd, buf);
        } finally {
          fs.closeSync(f);
        }
      }
      // 进度回调可能没覆盖完全部字节（小文件一次下完不触发更新），按实际读到的补齐
      if (buf.byteLength > lastReceived) {
        task.downloadedSize += buf.byteLength - lastReceived;
        if (onBytes) {
          onBytes(task);
        }
      }
      await SpeedLimiter.getInstance().throttle(task.id, task.url, buf.byteLength);
      this.noteSegBodySource(task, seg.index, 'WebView 下载');
      return buf;
    } catch (e) {
      task.downloadedSize = Math.max(0, task.downloadedSize - lastReceived);
      if (onBytes) {
        onBytes(task);
      }
      throw e as Error;
    } finally {
      try {
        fs.unlinkSync(tmpPath);
      } catch (e) {
        // 临时文件删不掉也不阻塞
      }
    }
  }

  /**
   * r232：经 WebView 的“下载”拉解密密钥（16/32 字节的小文件）。
   * 背景：r229 给分片和初始化分片加了 WebView 下载兜底，但解密密钥的拉取漏了——
   * 三处 decrypt 方法里密钥原生 403 后只试 WebView fetch，而密钥文件和 .ts 一样没有
   * CORS 头，fetch 直接 "Failed to fetch"，整个 HLS 任务没等分片下载就死了，
   * 所以日志里一次都没出现过“改走 WebView 下载”。密钥走下载（不走 CORS）才能拿到。
   * 密钥不计入下载进度（不写 downloadedSize），下到临时文件读完就删。
   */
  private async fetchKeyViaWebViewDownload(keyUri: string, task: DownloadTaskInfo): Promise<ArrayBuffer> {
    if (!WebViewDownloader.available()) {
      throw new Error('WebView 未就绪');
    }
    const tmpPath: string = `${TempDirs.taskTempDir(task)}/.hls_key_${task.id}_${Date.now()}_${++HlsDownloader.fetchTmpSeq}.tmp`;
    try {
      await WebViewDownloader.download(keyUri, tmpPath);
      const stat: fs.Stat = fs.statSync(tmpPath);
      if (stat.size <= 0) {
        throw new Error('WebView 下载的密钥是空文件');
      }
      const f: fs.File = fs.openSync(tmpPath, fs.OpenMode.READ_ONLY);
      try {
        const buf: ArrayBuffer = new ArrayBuffer(stat.size);
        readFullyExact(f.fd, buf);
        return buf;
      } finally {
        fs.closeSync(f);
      }
    } finally {
      try {
        fs.unlinkSync(tmpPath);
      } catch (e) {
        // 临时文件删不掉也不阻塞
      }
    }
  }

  /** 经 WebView 拉一个分片（浏览器 TLS 指纹 + Cookie）：边收边加进度。 */
  private async fetchSegmentViaWebView(task: DownloadTaskInfo, seg: HlsSegment,
    headers: Record<string, string>,
    onBytes?: (task: DownloadTaskInfo) => void): Promise<ArrayBuffer> {
    const buf: ArrayBuffer = await HlsDownloader.fetchCheckedWebBuffer(
      task, seg.uri, seg.byteRange, headers, false, onBytes);
    await SpeedLimiter.getInstance().throttle(task.id, task.url, buf.byteLength);
    this.noteSegBodySource(task, seg.index, 'WebView fetch');
    return buf;
  }

  /** r239：经 CDP 拉一个分片（页面 fetch 是子资源请求，Network.getResponseBody 在网络层
   * 读正文，CORS 拦不住）。BYTERANGE 分片跳过——页面 fetch 不能带 Range 头（会触发预检），
   * 由调用方退回 WebView fetch。进度一次算（CDP 不流式回传）。 */
  private async fetchSegmentViaCdp(task: DownloadTaskInfo, seg: HlsSegment,
    headers: Record<string, string>,
    onBytes?: (task: DownloadTaskInfo) => void): Promise<ArrayBuffer> {
    if (seg.byteRange.length > 0) {
      throw new Error('CDP 不支持 BYTERANGE 分片');
    }
    const referer: string = headers['Referer'] ?? task.referer ?? '';
    const buf: ArrayBuffer = await CdpFetcher.fetchArrayBuffer(seg.uri, referer);
    task.downloadedSize += buf.byteLength;
    if (onBytes) {
      onBytes(task);
    }
    await SpeedLimiter.getInstance().throttle(task.id, task.url, buf.byteLength);
    this.noteSegBodySource(task, seg.index, 'CDP');
    return buf;
  }

  /**
   * r544：经宿主 CDP 拉一个分片（与 fetchSegmentViaCdp 同口径，控制器换
   * 成根层常驻宿主）——挂起补片专用：用户停在任何页面宿主都在，不像
   * 浏览器页 CDP 级那样随浏览器页销毁而不可用。调用前宿主须已载入任务
   * 来源页（页面上下文决定 Referer/Cookie 语义，由 fetchParkedSegment
   * 负责建立）。BYTERANGE 同 fetchSegmentViaCdp 跳过。
   */
  private async fetchSegmentViaCdpHost(task: DownloadTaskInfo, seg: HlsSegment,
    onBytes?: (task: DownloadTaskInfo) => void): Promise<ArrayBuffer> {
    if (seg.byteRange.length > 0) {
      throw new Error('CDP 不支持 BYTERANGE 分片');
    }
    const headers: Record<string, string> = this.headersFor(task, seg.uri);
    const referer: string = headers['Referer'] ?? task.referer ?? '';
    const buf: ArrayBuffer = await CdpFetcher.fetchArrayBufferViaHost(seg.uri, referer);
    task.downloadedSize += buf.byteLength;
    if (onBytes) {
      onBytes(task);
    }
    await SpeedLimiter.getInstance().throttle(task.id, task.url, buf.byteLength);
    this.noteSegBodySource(task, seg.index, '宿主 CDP');
    return buf;
  }

  /**
   * r544：经宿主 Web 的 fetch 拉一个分片（与 fetchSegmentViaWebView 同
   * 口径，含 BYTERANGE 的 Range 头与边收边报进度，控制器换成常驻宿主）
   * ——挂起补片的末级。页面上下文 fetch 可能被 CORS 拦（.ts 常无 CORS
   * 头），所以排在宿主 CDP 之后，与浏览器页链的顺序哲学一致。
   */
  private async fetchSegmentViaHostFetch(task: DownloadTaskInfo, seg: HlsSegment,
    onBytes?: (task: DownloadTaskInfo) => void): Promise<ArrayBuffer> {
    const headers: Record<string, string> = this.headersFor(task, seg.uri);
    const buf: ArrayBuffer = await HlsDownloader.fetchCheckedWebBuffer(
      task, seg.uri, seg.byteRange, headers, true, onBytes);
    await SpeedLimiter.getInstance().throttle(task.id, task.url, buf.byteLength);
    this.noteSegBodySource(task, seg.index, '宿主 fetch');
    return buf;
  }

  /** r239：经 CDP 拉解密密钥（16/32 字节小文件，getResponseBody 稳拿）。 */
  private async fetchKeyViaCdp(keyUri: string, headers: Record<string, string>,
    task: DownloadTaskInfo): Promise<ArrayBuffer> {
    const referer: string = headers['Referer'] ?? task.referer ?? '';
    return await CdpFetcher.fetchArrayBuffer(keyUri, referer);
  }

  // ---------------- r247：Aria2 传输（实测能过 CDN 的那套，见 Aria2Bridge） ----------------
  // Aria2 下载是串行的（native 侧全局互斥锁，一次只跑一个会话），
  // 但单文件内部仍是 16 线程分段。失败时抛错，调用方落回原有链路。

  /** r247：经 Aria2 拉清单正文（下到临时文件再读成字符串）。 */
  private async fetchPlaylistViaAria2(playlistUrl: string, headers: Record<string, string>,
    task: DownloadTaskInfo): Promise<string> {
    const bridge: typeof import('./Aria2Bridge') | null = await HlsDownloader.getAria2();
    if (!bridge) {
      throw new Error('Aria2 不可用');
    }
    const tmpPath: string = `${TempDirs.taskTempDir(task)}/.hls_aria2_playlist_${task.id}_${Date.now()}_${++HlsDownloader.fetchTmpSeq}.tmp`;
    logInfo(`Aria2 拉清单: ${redactUrlForLog(playlistUrl)}`);
    // r605：单级时限竞速——超时按取消键掐断 native 会话快速回落，
    // 不陪握手卡死吃满 connect-timeout/max-tries（见常量注）。取消键
    // 独立于任务 runKey，掐清单不误伤同任务在途分片批。迟到落定的
    // fetchText 结果丢弃（竞速已判超时），其临时文件由 fetchText 的
    // finally 自清；未处理拒绝在此吞掉防 unhandled。
    const cancelKey: string = `${task.id}#playlist#${Date.now()}`;
    const fetchPromise: Promise<string> =
      bridge.fetchText(playlistUrl, headers, tmpPath, cancelKey, true);
    fetchPromise.catch((): void => {
      // 超时取消后的迟到拒绝：竞速分支已处置
    });
    let timer: number = -1;
    let text: string;
    try {
      text = await Promise.race([
        fetchPromise,
        new Promise<string>((_resolve: (v: string) => void,
          reject: (err: Error) => void): void => {
          timer = setTimeout((): void => {
            bridge.cancelDownload(cancelKey);
            reject(new Error(`Aria2 拉清单超时（${Math.round(HlsDownloader.ARIA2_PLAYLIST_TIMEOUT_MS / 1000)} 秒未回，已取消本级快速回落）`));
          }, HlsDownloader.ARIA2_PLAYLIST_TIMEOUT_MS);
        })
      ]);
    } finally {
      if (timer >= 0) {
        clearTimeout(timer);
      }
    }
    logInfo(`Aria2 拉清单完成: ${text.length} 字节`);
    return text;
  }

  /** r247：经 Aria2 拉一个分片。BYTERANGE 分片传 Range 区间（aria2 发 Range 请求头）。
   * r253：进度实时化——分片下载中 native 约每 200ms 报一次本分片已下载字节，
   * 按增量累加到 task.downloadedSize（多分片并行时各算各的增量，不互相覆盖）。 */
  private async fetchSegmentViaAria2(task: DownloadTaskInfo, seg: HlsSegment,
    headers: Record<string, string>,
    onBytes?: (task: DownloadTaskInfo) => void): Promise<ArrayBuffer> {
    const bridge: typeof import('./Aria2Bridge') | null = await HlsDownloader.getAria2();
    if (!bridge) {
      throw new Error('Aria2 不可用');
    }
    const tmpPath: string = `${TempDirs.taskTempDir(task)}/.hls_aria2_seg_${task.id}_${seg.index}.tmp`;
    let range: string = '';
    if (seg.byteRange.length > 0) {
      const parts: string[] = seg.byteRange.split('@');
      const len: number = parseInt(parts[0], 10);
      const off: number = parts.length > 1 ? parseInt(parts[1], 10) : 0;
      if (isNaN(len) || isNaN(off) || len <= 0 || off < 0) {
        throw new Error(`分片 BYTERANGE 非法: ${seg.byteRange}`);
      }
      range = `${off}-${off + len - 1}`;
    }
    logInfo(`Aria2 拉分片 ${seg.index}: ${redactUrlForLog(seg.uri)}`);
    // 本分片 native 已报字节数（增量基准）：进度回调报的是本分片绝对字节，
    // 转增量再累加；完成时按实际字节数补齐余量，不双算。
    // r456：带本轮取消键——暂停/取消时 native 按键摘除本分片（见 pause）。
    let segCompleted: number = 0;
    const segRunKey: string = this.runKeys.get(task.id) ?? '';
    this.aria2InFlightEnter(segRunKey);
    let buf: ArrayBuffer;
    try {
      buf = await bridge.fetchArrayBuffer(seg.uri, headers, tmpPath, range,
        (completed: number, total: number): void => {
          const delta: number = Math.max(0, completed - segCompleted);
          segCompleted = completed;
          task.downloadedSize += delta;
          if (onBytes) {
            onBytes(task);
          }
        }, segRunKey, true);
    } finally {
      this.aria2InFlightLeave(segRunKey);
    }
    if (seg.byteRange.length > 0) {
      // Range 语义：aria2 下到的应正好是该区间；服务器若回 200（整文件）长度会对不上，
      // 抛错落回原有链路（WebView 下载会整文件拉下来再截区间）。
      const wantLen: number = parseInt(seg.byteRange.split('@')[0], 10);
      if (buf.byteLength !== wantLen) {
        throw new Error(`Aria2 分片 BYTERANGE 长度不对: 要 ${wantLen}，得 ${buf.byteLength}`);
      }
    }
    // 进度回调可能因节流丢了尾巴：按实际拿到的字节数补齐余量（只加余量，不双算）。
    task.downloadedSize += Math.max(0, buf.byteLength - segCompleted);
    if (onBytes) {
      onBytes(task);
    }
    await SpeedLimiter.getInstance().throttle(task.id, task.url, buf.byteLength);
    this.noteSegBodySource(task, seg.index, 'Aria2');
    return buf;
  }

  /** r463：读 Aria2 批量下载落下的临时文件（与 Aria2Bridge.fetchArrayBuffer 的
   * 读法同口径：空文件算失败；临时文件的删除由调用方负责）。 */
  private static readAria2TmpFile(tmpPath: string): ArrayBuffer {
    const stat: fs.Stat = fs.statSync(tmpPath);
    if (stat.size <= 0) {
      throw new Error('Aria2 拉到的文件是空的');
    }
    const f: fs.File = fs.openSync(tmpPath, fs.OpenMode.READ_ONLY);
    try {
      const buf: ArrayBuffer = new ArrayBuffer(stat.size);
      readFullyExact(f.fd, buf);
      return buf;
    } finally {
      fs.closeSync(f);
    }
  }

  /**
   * r463：一批分片的批量结算——整批先走一次 Aria2 单会话批量下载（一个会话
   * 挂满本批分片并发下，见 Aria2Bridge.downloadBatch），逐片结果填进
   * settledBufs/settledErrs，口径与此前逐片 Promise.all 调 fetchSegment 一致：
   * - 批量成功 → 读临时文件成 ArrayBuffer（BYTERANGE 长度校验、进度按实际
   *   字节补齐、限速节流，都与 fetchSegmentViaAria2 的收尾一致）；
   * - 批量取消 → 该片记取消错误，不走兜底（结算层按“停止”处理，同 r456）；
   * - 批量失败（或整批没跑起来且不是取消）→ 该片走 fetchSegmentAfterAria2
   *   兜底链（跳过 Aria2 首试——批量里已经试过一轮），多片并发跑；
   * - 桥不可用 → 整批退回旧逐片路径（fetchSegment 逐片调）。
   * 批量期间的进度增量按逐片已报字节累加（同 fetchSegmentViaAria2 的
   * segCompleted 口径）；失败片已报的增量不回扣，与旧单片路径一致
   * （写盘/暂停收尾时按真实落盘字节重新锚定）。
   */
  /** r585：尾部竞速的备用路——原生直拉同一片（BYTERANGE 带 Range 头、
   * fetchRange 校验 206）。刻意不走 Aria2/WebView：临时文件路径与原请求
   * 同名会互踩；不碰判死/打标计数，失败只丢弃、不计三振。进度增量记在
   * counted 里，败者由调用方扣回。 */
  private async fetchTailHedgeNative(task: DownloadTaskInfo, seg: HlsSegment,
    counted: TailHedgeCounted): Promise<ArrayBuffer> {
    const headers: Record<string, string> = this.headersFor(task, seg.uri);
    let buf: ArrayBuffer;
    if (seg.byteRange.length > 0) {
      const parts: string[] = seg.byteRange.split('@');
      const len: number = parseInt(parts[0], 10);
      const off: number = parts.length > 1 ? parseInt(parts[1], 10) : 0;
      if (isNaN(len) || isNaN(off) || len <= 0 || off < 0) {
        throw new Error(`分片 BYTERANGE 非法: ${seg.byteRange}`);
      }
      buf = await HlsDownloader.fetchRangeExact(seg.uri, off, off + len - 1, headers);
      if (!counted.settled) {
        counted.bytes += buf.byteLength;
        task.downloadedSize += buf.byteLength;
      }
    } else {
      let lastReceived: number = 0;
      buf = await HttpClient.fetchArrayBufferWithProgress(seg.uri, headers,
        (received: number): void => {
          const delta: number = received - lastReceived;
          lastReceived = received;
          if (delta > 0 && !counted.settled) {
            counted.bytes += delta;
            task.downloadedSize += delta;
          }
        });
      if (buf.byteLength > lastReceived && !counted.settled) {
        counted.bytes += buf.byteLength - lastReceived;
        task.downloadedSize += buf.byteLength - lastReceived;
      }
    }
    await SpeedLimiter.getInstance().throttle(task.id, task.url, buf.byteLength);
    return buf;
  }

  /** r585：给单片拉取包尾部竞速。原请求在途超 TAIL_HEDGE_AFTER_MS 未
   * 完成、批内同时竞速未封顶、该片未竞速过、未暂停/取消时，另起原生
   * 备用路；先成功者胜。竞速失败不结算错误、等原请求；原请求先失败则
   * 等竞速结果（竞速也失败才抛原错误）。败者结果丢弃、不写盘；竞速
   * 败者的进度增量扣回（原请求败者的增量由批尾重锚收敛，同既有口径）。 */
  private async withTailHedge(task: DownloadTaskInfo, seg: HlsSegment,
    state: TailHedgeState | null,
    primary: () => Promise<ArrayBuffer>): Promise<ArrayBuffer> {
    if (!state) {
      return await primary();
    }
    const t0: number = Date.now();
    let primaryDone: boolean = false;
    const primaryP: Promise<HedgeResult> = primary().then(
      (buf: ArrayBuffer): HedgeResult => {
        primaryDone = true;
        return { buf: buf, isHedge: false };
      },
      (e: Object): HedgeResult => {
        primaryDone = true;
        throw e instanceof Error ? e : new Error(`${e}`);
      });
    const timerP: Promise<null> = new Promise<null>((resolve: (v: null) => void): void => {
      setTimeout((): void => resolve(null), TAIL_HEDGE_AFTER_MS);
    });
    const first: HedgeResult | null = await Promise.race([primaryP, timerP]);
    if (first !== null || primaryDone) {
      return (await primaryP).buf;
    }
    if (state.active >= TAIL_HEDGE_MAX || state.hedged.has(seg.index) ||
      this.pauseFlags.has(task.id) || this.cancelFlags.has(task.id)) {
      return (await primaryP).buf;
    }
    state.hedged.add(seg.index);
    state.active++;
    logInfo(`尾部竞速：分片 ${seg.index} 原请求已 ${Date.now() - t0}ms 未完成，另起原生备用路竞速（在途竞速 ${state.active}/${TAIL_HEDGE_MAX}）`);
    const counted: TailHedgeCounted = { bytes: 0, settled: false };
    const settleCounted = (deduct: boolean): void => {
      if (counted.settled) {
        return;
      }
      counted.settled = true;
      if (deduct && counted.bytes > 0) {
        task.downloadedSize = Math.max(0, task.downloadedSize - counted.bytes);
      }
      counted.bytes = 0;
    };
    const hedgeP: Promise<HedgeResult> = this.fetchTailHedgeNative(task, seg, counted)
      .then((buf: ArrayBuffer): HedgeResult => {
        state.active--;
        return { buf: buf, isHedge: true };
      }, (e: Object): HedgeResult => {
        state.active--;
        settleCounted(true);
        throw e instanceof Error ? e : new Error(`${e}`);
      });
    try {
      const winner: HedgeResult = await Promise.any([primaryP, hedgeP]);
      if (winner.isHedge) {
        settleCounted(false);
        logInfo(`尾部竞速：分片 ${seg.index} 备用路先完成（${Date.now() - t0}ms），原请求结果将丢弃`);
        this.noteSegBodySource(task, seg.index, '尾部竞速原生');
      } else {
        hedgeP.then((_r: HedgeResult): void => {
          settleCounted(true);
        }, (_e: Object): void => {
          // 失败路径已在 hedgeP 内结算扣回
        });
      }
      return winner.buf;
    } catch (e) {
      settleCounted(true);
      return (await primaryP).buf;
    }
  }

  /** r615：封顶工人池——在途恒 ≤ cap，任一片结算立即补发下一片
   * （普通链路滑动窗口的非 Aria2 分支共用；fn 自行结算不抛错） */
  private async runCappedPool(count: number, cap: number,
    fn: (idx: number) => Promise<void>): Promise<void> {
    let cursor: number = 0;
    const worker = async (): Promise<void> => {
      while (cursor < count) {
        const idx: number = cursor;
        cursor++;
        const t0: number = Date.now();
        await fn(idx);
        const ms: number = Date.now() - t0;
        if (ms > 10000) {
          logInfo(`滑动窗口慢片：池内第 ${idx} 项耗时 ${ms}ms（窗口其余片已补发推进，不陪等）`);
        }
      }
    };
    const workers: Promise<void>[] = [];
    const n: number = Math.min(Math.max(1, cap), count);
    for (let w = 0; w < n; w++) {
      workers.push(worker());
    }
    await Promise.all(workers);
  }

  private async fetchBatchSettled(task: DownloadTaskInfo, batch: HlsSegment[],
    settledBufs: (ArrayBuffer | null)[], settledErrs: (Error | null)[],
    onBytes?: (task: DownloadTaskInfo) => void,
    onSessionWait?: (waiting: boolean) => void,
    remainingSegs: number = 0): Promise<void> {
    // r585：尾部竞速资格——剩余未完成 ≤ 并发数且非慢速模式（慢速是限速
    // 保护，不另起重复请求）。接管/浏览器链分支在下方先行返回、不经竞速。
    const tailState: TailHedgeState | null =
      (remainingSegs > 0 && remainingSegs <= HlsDownloader.concurrency() &&
        !this.slowTasks.has(task.id))
        ? { active: 0, hedged: new Set<number>() } : null;
    // r473：本函数内一切字节进度（批量进度/成功补齐/兜底分片）都意味着
    // 本任务已在出数据——先把会话等待封口（兜底路径不经桥的等待回调，
    // 靠这里补清），再透传原回调。聚合口径在 start 的 sessionWaitCb。
    const onBytesOrig: ((task: DownloadTaskInfo) => void) | undefined = onBytes;
    onBytes = (t: DownloadTaskInfo): void => {
      if (onSessionWait) {
        onSessionWait(false);
      }
      if (onBytesOrig) {
        onBytesOrig(t);
      }
    };
    // r555：落盘标复核判读（见 restoredMarkTasks 注）——复核名单里的
    // 任务第一批强制按未打标直通链走（forcePlainBatch）；第二批起步
    // 先评估复核批出活：普通路线出过活 → 摘标（落盘同清）并继续直
    // 通；仍全灭 → 转正进 browserOnlyTasks、本批起恢复已打标分支。
    // 评估只在批界做一次，之后两集皆清、零残留状态。
    let forcePlainBatch: boolean = false;
    if (this.restoredMarkTasks.has(task.id)) {
      // r609：落盘探针配方已 seed 且路线实证 2xx 时跳过复核批——配方
      // 只在探针 2xx 建成接管时落盘，证据强于 browserOnly 标本身，
      // 复核防的「普通站误标」在此不成立。旧口径第一批强制直通：
      // Aria2/原生/uTLS(清单主机)三级 403 后旁听热身扫掠补齐首批
      // 4 片烧约 20s，才在批界建接管改打播放器主机（11:29:07–27
      // 实证）。跳过后本批即 maybeStartTakeover 直达接管；配方失效
      // 时接管判死回落旁听重探，口径不变
      const seeded: DiagTakeoverVerdict | null =
        CdpPassiveSniffer.takeoverVerdict(task.id);
      const seededOk: boolean = seeded !== null &&
        ((seeded.p7Status >= 200 && seeded.p7Status < 300) ||
          (seeded.p1Status >= 200 && seeded.p1Status < 300));
      if (seededOk && !this.restoredMarkBatchRan.has(task.id)) {
        this.restoredMarkTasks.delete(task.id);
        this.restoredMarkBatchRan.delete(task.id);
        this.browserOnlyTasks.add(task.id);
        logInfo(`标记复核：任务 ${task.id} 探针配方在手（P7=${seeded?.p7Status} P1=${seeded?.p1Status}），跳过复核直通批，标记转正直达接管判读`);
      } else if (!this.restoredMarkBatchRan.has(task.id)) {
        this.restoredMarkBatchRan.add(task.id);
        forcePlainBatch = true;
        logInfo(`标记复核：任务 ${task.id} 第一批按直通链走（复核落盘 browserOnly 标记）`);
      } else if (this.plainRouteProven(task.id)) {
        this.restoredMarkTasks.delete(task.id);
        this.restoredMarkBatchRan.delete(task.id);
        this.clearPersistedBrowserOnlyMark(task);
        forcePlainBatch = true;
        logInfo(`标记复核：任务 ${task.id} 普通路线已实际出活，落盘 browserOnly 标记不成立——已摘标（落盘同清），整任务转直通链`);
      } else {
        this.restoredMarkTasks.delete(task.id);
        this.restoredMarkBatchRan.delete(task.id);
        this.browserOnlyTasks.add(task.id);
        logInfo(`标记复核：任务 ${task.id} 普通路线仍全灭，落盘 browserOnly 标记转正，余下批次按已打标口径走`);
      }
    }
    // r513：整段切浏览器上下文的任务：整批直走浏览器链（跳过 Aria2 批量
    // 与原生兜底），逐片结算口径与桥不可用时的逐片路径一致。
    // r539：分支条件扩到 host 标记任务——它们与已打标任务同走浏览器
    // 上下文，差别只在分支内部：host 标记任务没有「独立 uTLS 级」
    //（未热身必 403），pending 全量直入浏览器链；接管判读对两者一致。
    // r555：复核批/摘标批强制落到下方直通分支（forcePlainBatch）。
    if ((this.browserOnlyTasks.has(task.id) || this.hostGateTasks.has(task.id)) && !forcePlainBatch) {
      // r516：记本批耗时——旧版整批靠超时结算时日志里只有一个总时长，
      // 分不清是通道慢还是某一级在干等；配合链内各级耗时日志一起看。
      const browserBatchStart: number = Date.now();
      const markedTask: boolean = this.browserOnlyTasks.has(task.id);
      // r539：批次边界先判读直拉接管（探针结论成立则建状态、旁听收尾）
      this.maybeStartTakeover(task, batch[0].index);
      const takeover: TakeoverState | undefined = this.takeoverStates.get(task.id);
      // r532：浏览器链之前先走「uTLS 直拉」级：本级单片失败不结算
      // 错误——该片回落浏览器链继续（不判死任务），只累计失败数；累计
      // 3 片或 BYTERANGE/桥不可用判死本级后，剩余片整段回落浏览器链。
      // r533：串行改 4 路工人池——每路工人取下一片之前查本级判死标记与
      // 暂停/取消标志（与旁听 waitSegment 的停止口径一致）：判死时未取的
      // 片回落浏览器链；标志已置时未取的片按取消结算，start() 的停止判定
      // 会接住。在途片允许自然落定，落定后不再补新片。失败计数与判死都
      // 发生在事件循环的同步段内（ArkTS 单线程），无竞态。
      // r534：本级启动记账与单片失败计数/判死抽成共用小函数
      // （ensureUtlsLevelStarted / noteUtlsSegmentFailure），单片路径
      // （fetchSegment、fetchSegmentAfterAria2 尾巴）经
      // fetchSegmentViaUtlsCounted 复用同一套口径，语义与 r533 逐项一致。
      const pendingIdx: number[] = [];
      // r607：批耗时分段记账——旧口径「本批用时」含接管段+回落段，
      // 220s 批看不出慢在哪段（部分结算只截回落段、接管长尾不在内）
      let takeoverMs: number = 0;
      let fallbackMs: number = 0;
      if (takeover) {
        const takeoverT0: number = Date.now();
        // r539：接管批——本批先由接管路线并发拉（r565 起自适应并发 2–8 路），失败/判死后的片
        // 进 pendingIdx，与下面既有的浏览器链回落段无缝衔接（旁听按
        // 已下集合续抄，已下账共用 hlsDoneSegments，不重不丢）
        const pending: number[] = await this.runTakeoverPool(
          task, batch, settledBufs, settledErrs, onBytes, takeover);
        takeoverMs = Date.now() - takeoverT0;
        for (const p of pending) {
          pendingIdx.push(p);
        }
        if (pendingIdx.length === 0 &&
          (this.parkedSegs.get(task.id)?.size ?? 0) === 0) {
          // 本批全由接管拿下：清掉可能残留的旁听会话（更早批次回落时
          // 重开过的话），别让它在后台继续陪跑整页。
          // 但有挂起片时在场会话是补片泵的命脉——旧口径每批批尾无条件
          // stopSession，把补片会话中途杀掉（「任务结束，会话关闭」），
          // 下一片/下一轮被迫重建会话+重载来源页+重跑探针电池+
          // AVSession/长时任务升级降级抖动（2026-12-14 09:46-09:48
          // 实证）。挂起清零后的第一批全接管结算自会走到这里收尾。
          CdpPassiveSniffer.stopSession(task.id);
        }
      } else if (markedTask && !this.utlsDeadTasks.has(task.id)) {
        this.ensureUtlsLevelStarted(task);
        let utlsCursor: number = 0;
        const utlsWorker = async (): Promise<void> => {
          while (utlsCursor < batch.length) {
            if (this.utlsDeadTasks.has(task.id)) {
              // 本级已被判死：未取的片全部回落浏览器链（同步抽干，
              // 其他工人随后见游标到尾自行退出）
              while (utlsCursor < batch.length) {
                pendingIdx.push(utlsCursor);
                utlsCursor++;
              }
              return;
            }
            if (this.cancelFlags.has(task.id) || this.pauseFlags.has(task.id)) {
              // 已暂停/取消：未取的片按取消结算，不再补新片
              while (utlsCursor < batch.length) {
                settledErrs[utlsCursor] = new Error('ARIA2_CANCELLED: 下载已被暂停取消');
                utlsCursor++;
              }
              return;
            }
            const idx: number = utlsCursor;
            utlsCursor++;
            try {
              settledBufs[idx] = await this.fetchSegmentViaUtls(task, batch[idx], onBytes);
              this.noteDisplaySegment(task, batch[idx].index);
            } catch (e) {
              const err: Error = HttpClient.normalizeError(e as Object);
              // r534：计数/判死/日志与 r533 逐项一致，抽到共用小函数
              // （判死已在判死点发生时只回落、不再计数）
              this.noteUtlsSegmentFailure(task, batch[idx].index, err);
              pendingIdx.push(idx);
            }
          }
        };
        const utlsWorkers: Promise<void>[] = [];
        const workerCount: number = Math.min(UTLS_CONCURRENCY, batch.length);
        for (let w = 0; w < workerCount; w++) {
          utlsWorkers.push(utlsWorker());
        }
        await Promise.all(utlsWorkers);
      } else {
        for (let idx = 0; idx < batch.length; idx++) {
          pendingIdx.push(idx);
        }
      }
      if (pendingIdx.length > 0) {
        if (this.cancelFlags.has(task.id) || this.pauseFlags.has(task.id)) {
          // uTLS 段期间已被暂停/取消：待回落片不再进浏览器链，按取消结算，
          // start() 的停止判定会接住（与工人取片前的标志检查同口径）
          for (const idx of pendingIdx) {
            settledErrs[idx] = new Error('ARIA2_CANCELLED: 下载已被暂停取消');
          }
        } else {
          // r562：回落浏览器链并发封顶 UTLS_CONCURRENCY 路游标池——
          // 接管期批长放大到 32 后，接管判死/整批失败的回落片可达
          // 十余片，原 Promise.all 全并发跑浏览器链会 stampede 旁听/
          // 页面各级；封顶后最大并发与批长 4 时逐项一致，逐片口径不变。
          // r602：部分结算/滑动推进——回落段不再等全部回落片落定才结算
          // 整批（2026-12-14 真机 32 片批被 4 片旁听长尾拖到 306 秒，
          // 已就绪的 28 片陪等、写盘与后续批全停）。回落开始后
          // BROWSER_FB_PARTIAL_MS 仍未结算的片先按挂起类错误结算
          // （convertParkedErrors 转挂起集、start 按缺口暂存推进），
          // 在途工人独立异步收口：迟到成功直接落暂存并摘挂起（下一批
          // 批头 flushSpool 按序写掉），迟到失败维持挂起由补片泵收；
          // 未被工人取到的片同样先挂起、工人不再取旧批新片（防与下一
          // 批回落工人叠加 stampede 旁听）。detached 集是批结算与迟到
          // 收口的互斥凭据：结算先到则工人不写 settledBufs，工人先到
          // 则结算跳过该片（单线程同步段内判定，无竞态）。
          const fbT0: number = Date.now();
          let fbCursor: number = 0;
          let fbPartial: boolean = false;
          const fbDetached: Set<number> = new Set<number>();
          const fbWorker = async (): Promise<void> => {
            while (fbCursor < pendingIdx.length && !fbPartial) {
              const idx: number = pendingIdx[fbCursor];
              fbCursor++;
              // r543：本轮已实证后台分离（短路闩）且此刻仍在后台——不再逐片
              // 跑浏览器链（每片都要叠满各级超时，是长挂批的成因之一），
              // 直接按挂起类错误结算，下面的 convertParkedErrors 转入挂起集；
              // 回前台后 isAppForeground 现查现失效，链路自动恢复现跑
              if (this.parkLatchTasks.has(task.id) && !WebViewFetcher.isAppForeground()) {
                settledErrs[idx] = new Error(`${ERR_WEBVIEW_UNAVAILABLE}: 应用在后台，浏览器组件已分离（本轮已确认，挂起待补）`);
                continue;
              }
              try {
                const buf: ArrayBuffer =
                  await this.fetchSegmentViaBrowserChain(task, batch[idx], onBytes);
                if (!fbDetached.has(idx)) {
                  settledBufs[idx] = buf;
                  this.noteDisplaySegment(task, batch[idx].index);
                } else if (this.parkedSegs.get(task.id)?.has(batch[idx].index)) {
                  // r602 迟到收口：批次已按挂起结算、本片仍在挂起集——
                  // 落暂存并摘挂起，写盘由 flushSpool 按序推进；补片泵
                  // 若已先补到（挂起集已无此片）则丢弃本缓冲防重复暂存
                  try {
                    this.spoolBuf(task, batch[idx], buf);
                    this.parkedSegs.get(task.id)?.delete(batch[idx].index);
                    this.noteDisplaySegment(task, batch[idx].index);
                    logInfo(`分片 ${batch[idx].index} 回落迟到成功，已落暂存并摘除挂起（批次此前已部分结算）`);
                  } catch (e2) {
                    logWarn(`分片 ${batch[idx].index} 回落迟到落暂存失败（${HttpClient.normalizeError(e2 as Object).message}），维持挂起待补`);
                  }
                }
              } catch (e) {
                if (!fbDetached.has(idx)) {
                  settledErrs[idx] = HttpClient.normalizeError(e as Object);
                } else {
                  logInfo(`分片 ${batch[idx].index} 回落迟到失败（${HttpClient.normalizeError(e as Object).message}），维持挂起待补`);
                }
              }
            }
          };
          const fbWorkers: Promise<void>[] = [];
          const fbCount: number = Math.min(UTLS_CONCURRENCY, pendingIdx.length);
          for (let w = 0; w < fbCount; w++) {
            fbWorkers.push(fbWorker());
          }
          const fbAll: Promise<void> = Promise.all(fbWorkers).then((): void => undefined);
          const fbDoneInTime: boolean = await Promise.race([
            fbAll.then((): boolean => true),
            new Promise<boolean>((resolve: (v: boolean) => void): void => {
              setTimeout((): void => resolve(false),
                HlsDownloader.BROWSER_FB_PARTIAL_MS);
            })
          ]);
          if (!fbDoneInTime) {
            // r607：暂停/取消中同样部分结算——旧口径暂停时 await 全部
            // 工人自然落定，整批陪等最慢回落片（与接管段暂停陪等同
            // 病）。暂停态 detached 片按取消结算（不进挂起集、续传重
            // 拉，在途迟到成功丢弃）；非暂停照旧挂起类错误转挂起集
            const stopping: boolean =
              this.cancelFlags.has(task.id) || this.pauseFlags.has(task.id);
            fbPartial = true;
            let detachedCount: number = 0;
            for (const idx of pendingIdx) {
              if (settledBufs[idx] === null && settledErrs[idx] === null) {
                fbDetached.add(idx);
                settledErrs[idx] = stopping ?
                  new Error('ARIA2_CANCELLED: 下载已被暂停取消') :
                  new Error(
                    `${ERR_WEBVIEW_UNAVAILABLE}: 回落分片 ${batch[idx].index} 超过部分结算时限先行挂起待补（在途抓取继续异步收口）`);
                detachedCount++;
              }
            }
            if (detachedCount > 0) {
              logInfo(stopping ?
                `浏览器上下文批量部分结算：暂停/取消中 ${detachedCount} 片回落未落定按取消结算，批次不等长尾` :
                `浏览器上下文批量部分结算：${detachedCount} 片回落未落定先行挂起，批次不等长尾（在途片异步收口/补片泵补抓）`);
            }
          }
          fallbackMs = Date.now() - fbT0;
        }
      }
      // r543/r552：浏览器组件不可用类的结算错误转挂起（网络活路或
      // 已打标/host 标记任务，见 convertParkedErrors 内注）
      this.convertParkedErrors(task, batch, settledBufs, settledErrs, onBytes);
      const okCount: number = settledBufs.filter((b: ArrayBuffer | null): boolean => b !== null).length;
      // r542：r540 在此加的「结算后把显示计数前推到本批前沿」已撤——它只
      // 覆盖本分支、且只在整批结算时才动：旁听慢批结算前计数仍恒 0，
      // sessionNative / Aria2 分支更完全不经此点。显示计数改由各供片路
      // 径在每片到手时经 noteDisplaySegment 回写（见该方法注），本处只
      // 剩结算日志
      // r561：零进展结算日志抽稀（见 zeroBatchStreak 注）——首批照打，
      // 其后每 50 批打一行累计汇总；恢复进展时先补一行汇总再打本批。
      if (okCount === 0) {
        this.zeroBatchStreak++;
        if (this.zeroBatchStreak === 1) {
          logInfo(`浏览器上下文批量分片结算: 0/${batch.length} 片已就绪（本批用时 ${Date.now() - browserBatchStart}ms，接管 ${takeoverMs}ms/回落 ${fallbackMs}ms）`);
        } else if (this.zeroBatchStreak % 50 === 0) {
          logInfo(`浏览器上下文批量分片结算: 连续零进展已 ${this.zeroBatchStreak} 批（日志抽稀，中间批次省略）`);
        }
      } else {
        if (this.zeroBatchStreak > 1) {
          logInfo(`浏览器上下文批量分片结算: 此前连续零进展共 ${this.zeroBatchStreak} 批（日志抽稀汇总）`);
        }
        this.zeroBatchStreak = 0;
        logInfo(`浏览器上下文批量分片结算: ${okCount}/${batch.length} 片已就绪（本批用时 ${Date.now() - browserBatchStart}ms，接管 ${takeoverMs}ms/回落 ${fallbackMs}ms）`);
      }
      return;
    }
    // r579：已验证 uTLS 可用的普通任务整批直走 uTLS（口径同下方
    // sessionNative 分支：逐片结算、失败摘标记落回 fetchSegment）。
    if (this.utlsPreferredTasks.has(task.id)) {
      await this.runCappedPool(batch.length, HlsDownloader.concurrency(),
        async (idx: number): Promise<void> => {
        const seg: HlsSegment = batch[idx];
        try {
          settledBufs[idx] = await this.withTailHedge(task, seg, tailState,
            (): Promise<ArrayBuffer> => this.fetchSegmentViaUtls(task, seg, onBytes));
          this.noteDisplaySegment(task, seg.index);
        } catch (e) {
          this.utlsPreferredTasks.delete(task.id);
          logWarn(`分片 ${seg.index} uTLS 直拉失败（${HttpClient.normalizeError(e as Object).message}），摘除 uTLS 通道标记、该片改走原有链路`);
          try {
            settledBufs[idx] = await this.fetchSegment(task, seg, onBytes);
            this.noteDisplaySegment(task, seg.index);
          } catch (e2) {
            settledErrs[idx] = HttpClient.normalizeError(e2 as Object);
          }
        }
      });
      const okCount: number = settledBufs.filter((b: ArrayBuffer | null): boolean => b !== null).length;
      logInfo(`uTLS 直拉批量分片结算: ${okCount}/${batch.length} 片已就绪`);
      this.convertParkedErrors(task, batch, settledBufs, settledErrs, onBytes);
      return;
    }
    // r514：已验证「原生+会话头」可用的任务：整批直走该通道（跳过 Aria2
    // 批量），逐片结算口径与 browserOnly 分支一致。某片在该通道失败（会话
    // 可能已失效）→ 当场摘标记，该片落回 fetchSegment 的既有链路重试。
    if (this.sessionNativeTasks.has(task.id)) {
      await this.runCappedPool(batch.length, HlsDownloader.concurrency(),
        async (idx: number): Promise<void> => {
        const seg: HlsSegment = batch[idx];
        try {
          settledBufs[idx] = await this.withTailHedge(task, seg, tailState,
            (): Promise<ArrayBuffer> => this.fetchSegmentViaSessionNative(task, seg, onBytes));
          this.noteDisplaySegment(task, seg.index);
        } catch (e) {
          // r618：连接层失败（VPN 抖动/timeout/partial）多为瞬时，不摘
          // 会话标记免下一批重探针 churn；403 等非连接类才摘。
          if (!HttpClient.isConnectionError(e as Error)) {
            this.sessionNativeTasks.delete(task.id);
          }
          logWarn(`分片 ${seg.index} 原生+会话头失败（${(e as Error).message}），${HttpClient.isConnectionError(e as Error) ? '连接层瞬时失败保留会话标记' : '摘除会话通道标记'}、该片改走原有链路`);
          try {
            settledBufs[idx] = await this.fetchSegment(task, seg, onBytes);
            this.noteDisplaySegment(task, seg.index);
          } catch (e2) {
            settledErrs[idx] = HttpClient.normalizeError(e2 as Object);
          }
        }
      });
      const okCount: number = settledBufs.filter((b: ArrayBuffer | null): boolean => b !== null).length;
      logInfo(`原生+会话头批量分片结算: ${okCount}/${batch.length} 片已就绪`);
      // r543：兜底链落进浏览器级的不可用类错误转挂起（口径同浏览器分支）
      this.convertParkedErrors(task, batch, settledBufs, settledErrs, onBytes);
      return;
    }
    // r585：尾部批次（剩余 ≤ 并发）不走 Aria2 单会话批量——批量是整批
    // 屏障、慢片拖住整批且无法逐片竞速；改逐片 fetchSegment 并发（单片
    // 仍先试 Aria2）+ 尾部竞速，结算口径与桥不可用分支一致。
    if (tailState) {
      logInfo(`尾部批次：剩余 ${remainingSegs} 片 ≤ 并发 ${HlsDownloader.concurrency()}，逐片拉取并启用尾部竞速（慢片超 ${TAIL_HEDGE_AFTER_MS}ms 另起备用路）`);
      await this.runCappedPool(batch.length, HlsDownloader.concurrency(),
        async (idx: number): Promise<void> => {
        const seg: HlsSegment = batch[idx];
        try {
          settledBufs[idx] = await this.withTailHedge(task, seg, tailState,
            (): Promise<ArrayBuffer> => this.fetchSegment(task, seg, onBytes));
          this.noteDisplaySegment(task, seg.index);
        } catch (e) {
          settledErrs[idx] = HttpClient.normalizeError(e as Object);
        }
      });
      this.convertParkedErrors(task, batch, settledBufs, settledErrs, onBytes);
      return;
    }
    const bridge: typeof import('./Aria2Bridge') | null = await HlsDownloader.getAria2();
    if (!bridge || typeof bridge.downloadBatch !== 'function') {
      await this.runCappedPool(batch.length, HlsDownloader.concurrency(),
        async (idx: number): Promise<void> => {
        const seg: HlsSegment = batch[idx];
        try {
          settledBufs[idx] = await this.fetchSegment(task, seg, onBytes);
          this.noteDisplaySegment(task, seg.index);
        } catch (e) {
          settledErrs[idx] = HttpClient.normalizeError(e as Object);
        }
      });
      // r543：同上，浏览器不可用类错误转挂起
      this.convertParkedErrors(task, batch, settledBufs, settledErrs, onBytes);
      return;
    }
    // 组装批量项：请求头/Range/临时路径与 fetchSegmentViaAria2 逐字同口径。
    // Range 非法的片不进批量（记预置错误、稍后走兜底——与单片路径里
    // fetchSegmentViaAria2 先抛错再落兜底的行为一致）。
    const items: HlsAria2BatchItem[] = [];
    const itemBatchIdx: number[] = [];
    // r589：BYTERANGE 片不进 Aria2 批量，单独原生精确 Range 与批量并发跑
    // （混合批不拖慢普通片）；熔断已触发的任务同理（本就默认原生，此为保险）。
    const nativeRangeIdx: number[] = [];
    const nativePos: Map<number, number> = new Map<number, number>();
    const preErrs: Map<number, Error> = new Map<number, Error>();
    // r605：同主机 Aria2 TLS 熔断期内整批不进 Aria2（预置错误走既有
    // 兜底链逐片回落），不再逐批陪握手失败等待
    const aria2Cooling: boolean = this.aria2TlsCooling(batch[0].uri);
    if (aria2Cooling) {
      logInfo(`分片批跳过 Aria2 级（主机 ${BrowserGateHosts.hostOf(batch[0].uri)} TLS 熔断中），直接走回落链`);
    }
    for (let idx = 0; idx < batch.length; idx++) {
      const seg: HlsSegment = batch[idx];
      let range: string = '';
      if (seg.byteRange.length > 0) {
        const spec: ByteRangeSpec | null = parseByteRangeSpec(seg.byteRange);
        if (spec === null) {
          preErrs.set(idx, new Error(`分片 BYTERANGE 非法: ${seg.byteRange}`));
          continue;
        }
        nativeRangeIdx.push(idx);
        continue;
      }
      if (aria2Cooling) {
        preErrs.set(idx, new Error('Aria2 TLS 熔断中，跳过 Aria2 级直接回落'));
        continue;
      }
      nativePos.set(idx, items.length);
      itemBatchIdx.push(idx);
      items.push({
        url: seg.uri,
        outPath: `${TempDirs.taskTempDir(task)}/.hls_aria2_seg_${task.id}_${seg.index}.tmp`,
        headers: this.headersFor(task, seg.uri),
        range: range
      });
    }
    const nativeRangePromise: Promise<void> = this.runCappedPool(
      nativeRangeIdx.length, HlsDownloader.concurrency(),
      async (pos: number): Promise<void> => {
        const idx: number = nativeRangeIdx[pos];
        const seg: HlsSegment = batch[idx];
        const spec: ByteRangeSpec | null = parseByteRangeSpec(seg.byteRange);
        try {
          if (spec === null) {
            throw new Error(`分片 BYTERANGE 非法: ${seg.byteRange}`);
          }
          settledBufs[idx] = await this.fetchSegmentNativeRange(task, seg, spec, onBytes);
          this.noteDisplaySegment(task, seg.index);
        } catch (e) {
          try {
            settledBufs[idx] = await this.fetchSegmentAfterAria2(task, seg,
              this.headersFor(task, seg.uri), HttpClient.normalizeError(e as Object), onBytes);
            this.noteDisplaySegment(task, seg.index);
          } catch (e2) {
            settledErrs[idx] = HttpClient.normalizeError(e2 as Object);
          }
        }
      });
    const batchStartMs: number = Date.now();
    // r591：整批 BYTERANGE 时 items=0，不打 Aria2 批量行误导日志
    if (items.length > 0) {
      logInfo(`Aria2 批量拉分片 ${batch[0].index}~${batch[batch.length - 1].index}（${items.length} 片一会话${batch.length > HlsDownloader.concurrency() ? `，滑动窗口预取、在途由 Aria2 并发上限封顶、完成即补发` : ''}）: ${redactUrlForLog(batch[0].uri)}`);
    }
    if (nativeRangeIdx.length > 0) {
      logInfo(`BYTERANGE 分片 ${nativeRangeIdx.length} 片走原生Range(BYTERANGE) 精确区间，不进 Aria2 批量` +
        `（批 ${batch[0].index}~${batch[batch.length - 1].index}）`);
    }
    // 逐片已报字节（增量基准，同 fetchSegmentViaAria2 的 segCompleted）
    const segCompleted: number[] = new Array<number>(batch.length).fill(0);
    let results: HlsAria2BatchResult[] | null = null;
    let batchError: Error | null = null;
    const batchRunKey: string = this.runKeys.get(task.id) ?? '';
    if (items.length > 0) {
      this.aria2InFlightEnter(batchRunKey);
      try {
        results = await bridge.downloadBatch(items,
          (index: number, completed: number, total: number): void => {
            if (index < 0 || index >= itemBatchIdx.length) {
              return;
            }
            const bIdx: number = itemBatchIdx[index];
            const delta: number = Math.max(0, completed - segCompleted[bIdx]);
            segCompleted[bIdx] = completed;
            task.downloadedSize += delta;
            if (onBytes) {
              onBytes(task);
            }
          }, batchRunKey, onSessionWait, true);
      } catch (e) {
        // 整批没跑起来（native 缺失/参数非法）：不是取消就全片走兜底，
        // 是取消就全片记取消（与单片路径 fetchSegment 的取消上抛同语义）。
        batchError = HttpClient.normalizeError(e as Object);
      } finally {
        this.aria2InFlightLeave(batchRunKey);
      }
    }
    // r635：本批是否被切网打断（取消错误改走兜底重发、不当停止）
    const batchNetInterrupted: boolean = this.netSwitchInterrupted(task.id);
    const batchHasCancelled: boolean =
      (batchError !== null && HlsDownloader.isAria2Cancelled(batchError)) ||
      (results !== null && results.some((r: HlsAria2BatchResult): boolean => r.cancelled));
    if (batchNetInterrupted && batchHasCancelled) {
      logInfo('切网重连：Aria2 批次已被打断，取消片改走兜底链在新网络重发');
    }
    // 逐片归置：成功读文件、取消记错、失败攒起来并发走兜底
    const fallbackIdx: number[] = [];
    const fallbackErr: Map<number, Error> = new Map<number, Error>();
    for (let idx = 0; idx < batch.length; idx++) {
      // r591：BYTERANGE 片已由 nativeRangePromise 原生精确 Range 拉取，
      // 不得再进 Aria2 结果归置/兜底链——真机 bipbop 整批 BYTERANGE 时
      // 每片被重复拉一遍（原生+会话头），还把任务误标 sessionNative。
      if (nativeRangeIdx.includes(idx)) {
        continue;
      }
      const seg: HlsSegment = batch[idx];
      const pre: Error | undefined = preErrs.get(idx);
      if (pre) {
        fallbackIdx.push(idx);
        fallbackErr.set(idx, pre);
        continue;
      }
      if (batchError) {
        if (HlsDownloader.isAria2Cancelled(batchError) && !batchNetInterrupted) {
          settledErrs[idx] = batchError;
        } else {
          fallbackIdx.push(idx);
          fallbackErr.set(idx, batchError);
        }
        continue;
      }
      const pos: number | undefined = nativePos.get(idx);
      const r: HlsAria2BatchResult | undefined =
        (results && pos !== undefined) ? results[pos] : undefined;
      if (!r) {
        fallbackIdx.push(idx);
        fallbackErr.set(idx, new Error('Aria2 批量下载无结果'));
        continue;
      }
      if (r.cancelled) {
        if (batchNetInterrupted) {
          fallbackIdx.push(idx);
          fallbackErr.set(idx, new Error('切网打断 Aria2 批次，改走兜底链在新网络重发'));
        } else {
          settledErrs[idx] = new Error(r.error.length > 0 ? r.error : 'ARIA2_CANCELLED: 下载已被暂停取消');
        }
        continue;
      }
      if (!r.ok) {
        if (seg.byteRange.length > 0 && HlsDownloader.isAria2RangeIncompatible(r.error)) {
          this.tripByteRangeBreaker(task, r.error);
        }
        // r605：握手层失败记主机熔断（同批多片只开一次，见 note 内续期口径）
        this.noteAria2TlsFailure(seg.uri, r.error);
        logWarn(`分片 ${seg.index} Aria2 批量拉取失败，改试原有链路: ${r.error}`);
        fallbackIdx.push(idx);
        fallbackErr.set(idx, new Error(r.error));
        continue;
      }
      const tmpPath: string = `${TempDirs.taskTempDir(task)}/.hls_aria2_seg_${task.id}_${seg.index}.tmp`;
      try {
        const buf: ArrayBuffer = HlsDownloader.readAria2TmpFile(tmpPath);
        if (seg.byteRange.length > 0) {
          // 与单片路径同口径：Range 下到的应正好是该区间，长度不对抛错落兜底
          const wantLen: number = parseInt(seg.byteRange.split('@')[0], 10);
          if (buf.byteLength !== wantLen) {
            throw new Error(`Aria2 分片 BYTERANGE 长度不对: 要 ${wantLen}，得 ${buf.byteLength}`);
          }
        }
        // 进度回调可能因节流丢了尾巴：按实际字节补齐余量（只加余量，不双算）
        task.downloadedSize += Math.max(0, buf.byteLength - segCompleted[idx]);
        if (onBytes) {
          onBytes(task);
        }
        await SpeedLimiter.getInstance().throttle(task.id, task.url, buf.byteLength);
        settledBufs[idx] = buf;
        this.noteSegBodySource(task, seg.index, 'Aria2 批量');
        this.noteDisplaySegment(task, seg.index);
      } catch (e) {
        logWarn(`分片 ${seg.index} Aria2 批量结果读取失败，改试原有链路: ${(e as Error).message}`);
        fallbackIdx.push(idx);
        fallbackErr.set(idx, HttpClient.normalizeError(e as Object));
      } finally {
        try {
          fs.unlinkSync(tmpPath);
        } catch (e2) {
          // 临时文件删不掉也不阻塞
        }
        try {
          fs.unlinkSync(tmpPath + '.aria2');
        } catch (e2) {
          // 控制文件不存在就不管
        }
      }
    }
    // 失败片的临时文件清掉（aria2 可能留了半截文件；与单片路径
    // fetchArrayBuffer 的 finally 删临时文件同口径），再并发走兜底链。
    for (const idx of fallbackIdx) {
      const seg: HlsSegment = batch[idx];
      try {
        fs.unlinkSync(`${TempDirs.taskTempDir(task)}/.hls_aria2_seg_${task.id}_${seg.index}.tmp`);
      } catch (e) {
        // 不存在/删不掉都不阻塞
      }
      try {
        fs.unlinkSync(`${TempDirs.taskTempDir(task)}/.hls_aria2_seg_${task.id}_${seg.index}.tmp.aria2`);
      } catch (e) {
        // 控制文件不存在就不管
      }
    }
    await this.runCappedPool(fallbackIdx.length, HlsDownloader.concurrency(),
      async (pos: number): Promise<void> => {
      const idx: number = fallbackIdx[pos];
      const seg: HlsSegment = batch[idx];
      try {
        settledBufs[idx] = await this.fetchSegmentAfterAria2(task, seg,
          this.headersFor(task, seg.uri), fallbackErr.get(idx) ?? null, onBytes);
        this.noteDisplaySegment(task, seg.index);
      } catch (e) {
        settledErrs[idx] = HttpClient.normalizeError(e as Object);
      }
    });
    await nativeRangePromise;
    const okCount: number = settledBufs.filter((b: ArrayBuffer | null): boolean => b !== null).length;
    logInfo(`${items.length > 0 ? 'Aria2 批量' : '原生Range(BYTERANGE)'}分片结算: ${okCount}/${batch.length} 片已就绪（本批用时 ${Date.now() - batchStartMs}ms）`);
    // r543：兜底链（fetchSegmentAfterAria2 尾巴）落进浏览器级的不可用类
    // 错误转挂起——Aria2 主路是网络路径，个别片不许拖停整任务
    this.convertParkedErrors(task, batch, settledBufs, settledErrs, onBytes);
  }

  /** r247：经 Aria2 拉 fMP4 初始化分片。BYTERANGE 时按区间拉（必须是 206 语义，aria2 发 Range 头）。 */
  private async fetchInitSegmentViaAria2(uri: string, byteRange: string,
    headers: Record<string, string>, task: DownloadTaskInfo): Promise<ArrayBuffer> {
    const bridge: typeof import('./Aria2Bridge') | null = await HlsDownloader.getAria2();
    if (!bridge) {
      throw new Error('Aria2 不可用');
    }
    const tmpPath: string = `${TempDirs.taskTempDir(task)}/.hls_aria2_init_${task.id}_${Date.now()}_${++HlsDownloader.fetchTmpSeq}.tmp`;
    let range: string = '';
    if (byteRange.length > 0) {
      const parts: string[] = byteRange.split('@');
      const len: number = parseInt(parts[0], 10);
      const off: number = parts.length > 1 ? parseInt(parts[1], 10) : 0;
      if (isNaN(len) || isNaN(off) || len <= 0 || off < 0) {
        throw new Error(`初始化分片 BYTERANGE 非法: ${byteRange}`);
      }
      range = `${off}-${off + len - 1}`;
    }
    logInfo(`Aria2 拉初始化分片: ${redactUrlForLog(uri)}`);
    const buf: ArrayBuffer = await bridge.fetchArrayBuffer(uri, headers, tmpPath, range,
      undefined, '', true);
    if (byteRange.length > 0) {
      // Range 语义：aria2 下到的就是该区间，不用再截；但长度不对要报错
      const wantLen: number = parseInt(byteRange.split('@')[0], 10);
      if (buf.byteLength !== wantLen) {
        throw new Error(`Aria2 初始化分片长度不对: 要 ${wantLen}，得 ${buf.byteLength}`);
      }
    }
    return buf;
  }

  /** r247：经 Aria2 拉解密密钥（16/32 字节小文件）。 */
  private async fetchKeyViaAria2(keyUri: string, headers: Record<string, string>,
    task: DownloadTaskInfo): Promise<ArrayBuffer> {
    const bridge: typeof import('./Aria2Bridge') | null = await HlsDownloader.getAria2();
    if (!bridge) {
      throw new Error('Aria2 不可用');
    }
    const tmpPath: string = `${TempDirs.taskTempDir(task)}/.hls_aria2_key_${task.id}_${Date.now()}_${++HlsDownloader.fetchTmpSeq}.tmp`;
    logInfo(`Aria2 拉密钥: ${redactUrlForLog(keyUri)}`);
    return await bridge.fetchArrayBuffer(keyUri, headers, tmpPath, '', undefined, '', true);
  }

  /**
   * r247：拉解密密钥的统一入口：Aria2 → 原生 → WebView 下载 → CDP → WebView fetch。
   * Aria2 失败不抛，直接落回下一级；全部失败才抛错。三处解密（AES-CBC / SAMPLE-AES TS / SAMPLE-AES fMP4）共用。
   */
  private async fetchKeyBuffer(keyUri: string, headers: Record<string, string>,
    task: DownloadTaskInfo): Promise<ArrayBuffer> {
    try {
      return await this.fetchKeyViaAria2(keyUri, headers, task);
    } catch (e) {
      logWarn(`密钥 Aria2 拉取失败，改试原生: ${(e as Error).message}`);
    }
    try {
      return await HttpClient.fetchArrayBuffer(keyUri, headers);
    } catch (e) {
      if (HlsDownloader.is403(e as Error) && WebViewFetcher.hasWebController()) {
        // r515：先等 WebView 重新挂载（回前台续传竞态）。
        await WebViewFetcher.waitUntilReady(HlsDownloader.WEBVIEW_REMOUNT_WAIT_MS);
        logWarn(`密钥原生拉取 403，改走 WebView 下载: ${redactUrlForLog(keyUri)}`);
        try {
          return await this.fetchKeyViaWebViewDownload(keyUri, task);
        } catch (err) {
          logWarn(`密钥 WebView 下载也失败，改试 CDP: ${(err as Error).message}`);
          try {
            return await this.fetchKeyViaCdp(keyUri, headers, task);
          } catch (err2) {
            logWarn(`密钥 CDP 也失败，改试 WebView fetch: ${(err2 as Error).message}`);
            return await WebViewFetcher.fetchArrayBuffer(keyUri, headers);
          }
        }
      }
      throw HttpClient.normalizeError(e as Object);
    }
  }

  /** r546：waitSegment 的切片超时错误识别（文案口径：旁听：等待第 N 片超时）。 */
  private static isPassiveWaitTimeout(err: Error): boolean {
    return err.message.indexOf('旁听：等待第 ') === 0 && err.message.indexOf('超时') > 0;
  }

  /**
   * r516：经「被动旁听」抄一个分片（CdpPassiveSniffer）：不发新请求，等
   * 播放器自己把这片取回来、从 CDP 响应体抄出落盘后读走。进度与限速口径
   * 同 fetchSegmentViaCdp（拿到整片一次计入）。会话建不起来、扫掠收尾后
   * 仍缺这片、或 BYTERANGE 分片（按地址匹配会串片）→ 判死本级（本进程内
   * 不再试），抛错由链降级；单片等待超时/被暂停打断只是普通失败，会话还
   * 活着，后续批次可再等。
   * r546：等待中过漏接看门狗判读（见函数内注）——判漏接时抛
   * 「分片漏接：」前缀错误，不再等满总上限。
   */
  /**
   * r552：旁听软判死复活判读——判死在册但已无在场会话时，判死多半是
   * 会话级瞬时故障的残留（扫掠卡在别的分片致会话收尾、等待被收尾连
   * 坐：2026-12-10 11:32 补抓 1069 的等待因会话卡在 854 片收尾被判
   * 「旁听终止」、连坐把整任务的旁听级永久关死，此后每轮补抓一级都
   * 被跳过、只能拿存量死地址撞 403），摘除标记让本级重开会话；会话
   * 仍在场时维持判死（防同轮反复重开）。结构性判死（BYTERANGE）不
   * 复活。重开后若再死，既有路径会当场重新打上软判死，不成热循环。
   * 返回旁听级现在可否尝试。
   */
  private passiveSniffAllowed(taskId: string): boolean {
    if (this.passiveHardDeadTasks.has(taskId)) {
      return false;
    }
    if (!this.passiveDeadTasks.has(taskId)) {
      return true;
    }
    if (CdpPassiveSniffer.hasActiveSession()) {
      return false;
    }
    this.passiveDeadTasks.delete(taskId);
    logInfo(`旁听：任务 ${taskId} 的判死标记已无在场会话支撑（判死多为会话级瞬时故障残留），摘除标记重开会话`);
    return true;
  }

  private async fetchSegmentViaPassiveSniff(task: DownloadTaskInfo, seg: HlsSegment,
    onBytes?: (task: DownloadTaskInfo) => void): Promise<ArrayBuffer> {
    if (seg.byteRange.length > 0) {
      // r552：BYTERANGE 是结构性判死（与会话状态无关），进硬判死集，
      // passiveSniffAllowed 的复活对它无效
      this.passiveDeadTasks.add(task.id);
      this.passiveHardDeadTasks.add(task.id);
      throw new Error('旁听终止：BYTERANGE 分片不走旁听（多片共用一个地址，按地址匹配会串片）');
    }
    const segments: HlsSegment[] | undefined = this.playlistSegments.get(task.id);
    if (!segments) {
      throw new Error('旁听终止：无清单上下文（start 未登记分片表）');
    }
    const dir: string = TempDirs.taskTempDir(task); // r631：旁听抄片进临时子目录
    let infos: PassiveSegmentInfo[];
    const cachedInfos: PassiveInfoCacheEntry | undefined =
      this.passiveSegmentInfoCache.get(task.id);
    if (cachedInfos && cachedInfos.source === segments) {
      infos = cachedInfos.infos;
    } else {
      infos = segments.map((s: HlsSegment): PassiveSegmentInfo => {
        return { index: s.index, uri: s.uri, duration: s.duration };
      });
      this.passiveSegmentInfoCache.set(task.id, { source: segments, infos: infos });
    }
    // r527 诊断：P0 基线 = 现行「原生+会话头」口径中的身份三件（UA+Referer+
    // Cookie，按本分片地址现拼，与原生通道实际所发一致），随会话交给旁听器
    // 内的探针电池。Cookie 值只在内存里传递、不进日志（sessionHeadersFor
    // 本来就只回条数，这里也不记值）。
    const p0Session: SessionHeaderSet = this.sessionHeadersFor(task, seg.uri);
    const diagP0: Record<string, string> = {};
    for (const key of ['User-Agent', 'Referer', 'Cookie']) {
      const v: string | undefined = p0Session.headers[key];
      if (v !== undefined && v.length > 0) {
        diagP0[key] = v;
      }
    }
    // r549：把本任务的挂起缺片集交给旁听——已下计数在暂存模式下不是
    // 严格前缀，缺口片不得被计数播种标成已覆盖（详见 startSession）。
    const parkedSet: Set<number> | undefined = this.parkedSegs.get(task.id);
    const setupErr: string = await CdpPassiveSniffer.startSession(task.id, dir, infos,
      task.hlsDoneSegments, task.referer, diagP0, parkedSet);
    if (setupErr.length > 0) {
      // r518：「旁听等待：…」不是判死（会话被另一任务占用 / 应用在后台 /
      // 宿主未挂载）——本轮抛错走兜底级，但不打判死标记，后续批次照常再试。
      if (setupErr.indexOf('旁听等待') !== 0) {
        this.passiveDeadTasks.add(task.id);
      }
      throw new Error(setupErr);
    }
    // r546：等待改切片轮询 + 漏接看门狗（原先一等满额 180 秒）：每片
    // 时限到点先判读——等待已超阈值、且序号更大的片已被旁听抄到
    // （播放器已越过本片、本轮扫掠内不会再为它发请求）→ 判漏接抛专
    // 用错误，调用链赶在页面级 WebView 各级之前转常驻宿主路径定点
    // 补抓，不再陪整批干等到批级超时。其余情形（播放器尚未越过本
    // 片、会话刚起步）继续等，总上限与原口径一致（180 秒、同文案）。
    let path: string = '';
    const waitStartMs: number = Date.now();
    for (;;) {
      try {
        path = await CdpPassiveSniffer.waitSegment(task.id, seg.index,
          HlsDownloader.PASSIVE_WAIT_SLICE_MS,
          (): boolean => this.cancelFlags.has(task.id) || this.pauseFlags.has(task.id));
        break;
      } catch (e) {
        const err: Error = HttpClient.normalizeError(e as Object);
        if (err.message.indexOf('旁听终止') === 0) {
          this.passiveDeadTasks.add(task.id);
          throw err;
        }
        // 非切片超时（会话收尾/暂停取消打断/会话不存在）：原口径直抛
        if (!HlsDownloader.isPassiveWaitTimeout(err)) {
          throw err;
        }
        const elapsedMs: number = Date.now() - waitStartMs;
        // r606：等待中 CDP 进降级期且已等满一片切片——正文抄取已跳过，
        // 继续等不会有交付，转宿主路径 fetch 收口
        if (CdpPassiveSniffer.isCdpDegraded() &&
          elapsedMs >= HlsDownloader.PASSIVE_WAIT_SLICE_MS) {
          logWarn(`分片漏接：第 ${seg.index} 片等待中 CDP 进降级期（已等 ${Math.round(elapsedMs / 1000)} 秒），转宿主路径补抓`);
          throw new Error(`${HlsDownloader.SEGMENT_MISSED_PREFIX}第 ${seg.index} 片 CDP 降级，转宿主路径补抓`);
        }
        const snap: SniffWaitSnapshot | null = CdpPassiveSniffer.waitSnapshot(task.id);
        if (snap !== null && elapsedMs >= HlsDownloader.PASSIVE_MISS_THRESHOLD_MS &&
          snap.maxCovered > seg.index) {
          logWarn(`分片漏接：第 ${seg.index} 片未被旁听捕获（序号更大的第 ${snap.maxCovered} 片已先行抄到，本片已等 ${Math.round(elapsedMs / 1000)} 秒），转宿主路径补抓`);
          throw new Error(`${HlsDownloader.SEGMENT_MISSED_PREFIX}第 ${seg.index} 片未被旁听捕获，转宿主路径补抓`);
        }
        if (elapsedMs >= HlsDownloader.PASSIVE_WAIT_MS) {
          throw new Error(`旁听：等待第 ${seg.index} 片超时（${Math.round(HlsDownloader.PASSIVE_WAIT_MS / 1000)} 秒）`);
        }
      }
    }
    // 读抄到的分片文件（与 WebView 下载路同口径：读完删临时文件）
    // r549：stat 失败（文件不存在）不得把 fs 原始错误当本级失败抛出——
    // 那是覆盖标记与落盘脱钩的内部状态（计数播种误报），不是抓取失败。
    // 摘除标记后抛带专用标记的错误：补片链据此把本轮记为内部错误
    // （不烧安全阀），后续轮次旁听级以该片为真实目标重新捕获。
    let stat: fs.Stat;
    try {
      stat = fs.statSync(path);
    } catch (e) {
      CdpPassiveSniffer.uncoverIndex(task.id, seg.index);
      logWarn(`旁听：分片 ${seg.index} 标记已覆盖但正文文件不存在，摘除标记按未抄到处理`);
      throw new Error(`旁听正文未落盘: 分片 ${seg.index}（计数播种误报已覆盖）`);
    }
    if (stat.size <= 0) {
      CdpPassiveSniffer.uncoverIndex(task.id, seg.index);
      logWarn(`旁听：分片 ${seg.index} 标记已覆盖但正文为空，摘除标记按未抄到处理`);
      throw new Error(`旁听正文未落盘: 分片 ${seg.index}（空文件，已摘覆盖标记）`);
    }
    const f: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY);
    let buf: ArrayBuffer;
    try {
      buf = new ArrayBuffer(stat.size);
      readFullyExact(f.fd, buf);
    } finally {
      fs.closeSync(f);
    }
    try {
      fs.unlinkSync(path);
    } catch (e2) {
      // 临时文件删不掉也不阻塞
    }
    task.downloadedSize += buf.byteLength;
    if (onBytes) {
      onBytes(task);
    }
    await SpeedLimiter.getInstance().throttle(task.id, task.url, buf.byteLength);
    this.noteSegBodySource(task, seg.index, '旁听抄片');
    return buf;
  }

  /** r535：任务输出目录（标记落盘与 .hls_* 临时文件同口径，从 filePath 推）。 */
  private static taskDirOf(task: DownloadTaskInfo): string {
    return task.filePath.substring(0, task.filePath.lastIndexOf('/'));
  }

  /** r535：browserOnly 标记落盘文件路径（按任务输出目录一份）。 */
  private static browserOnlyMarksPath(task: DownloadTaskInfo): string {
    return `${HlsDownloader.taskDirOf(task)}/.hls_browser_only_marks.json`;
  }

  /**
   * r535：取某任务所在目录的落盘标记集合（首次访问时读盘载入、之后走
   * 内存镜像）。文件不存在/内容损坏一律按空集合处理（打标只是加速路，
   * 读不到最多退回进程内发现流程，绝不因此让下载失败）。
   */
  private loadBrowserOnlyMarks(task: DownloadTaskInfo): Set<string> {
    const dir: string = HlsDownloader.taskDirOf(task);
    const cached: Set<string> | undefined = this.browserOnlyPersisted.get(dir);
    if (cached) {
      return cached;
    }
    const ids: Set<string> = new Set<string>();
    this.browserOnlyPersisted.set(dir, ids);
    if (this.browserOnlyPersistLoaded.has(dir)) {
      return ids;
    }
    this.browserOnlyPersistLoaded.add(dir);
    try {
      const path: string = HlsDownloader.browserOnlyMarksPath(task);
      if (fs.accessSync(path)) {
        const stat: fs.Stat = fs.statSync(path);
        if (stat.size > 0) {
          const f: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY);
          let buf: ArrayBuffer;
          try {
            buf = new ArrayBuffer(stat.size);
            readFullyExact(f.fd, buf);
          } finally {
            fs.closeSync(f);
          }
          const text: string = new util.TextDecoder().decodeToString(new Uint8Array(buf));
          const parsed: string[] = JSON.parse(text) as string[];
          if (Array.isArray(parsed)) {
            for (const id of parsed) {
              if (typeof id === 'string' && id.length > 0) {
                ids.add(id);
              }
            }
          }
        }
      }
    } catch (e) {
      logWarn(`browserOnly 标记落盘记录读取失败（按无记录处理）: ${(e as Error).message}`);
    }
    return ids;
  }

  /** r535：把某目录的落盘标记集合写回文件（集合空则删文件，不留空壳）。 */
  private writeBrowserOnlyMarks(task: DownloadTaskInfo): void {
    const ids: Set<string> = this.loadBrowserOnlyMarks(task);
    const path: string = HlsDownloader.browserOnlyMarksPath(task);
    try {
      if (ids.size === 0) {
        try {
          fs.unlinkSync(path);
        } catch (e2) {
          // 文件不在就不管
        }
        return;
      }
      const f: fs.File = fs.openSync(path,
        fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.READ_WRITE);
      try {
        writeTextFully(f.fd, JSON.stringify(Array.from(ids)));
      } finally {
        fs.closeSync(f);
      }
    } catch (e) {
      logWarn(`browserOnly 标记落盘失败（本进程内仍生效，重启后需重新发现）: ${(e as Error).message}`);
    }
  }

  /**
   * r535：打 browserOnly 标记的唯一入口（内存集合 + 落盘镜像同写）。
   * 调用方保留各自原有的打标日志行，本函数不另打行（r555 否决行
   * 除外，否决时调用方的打标行由返回值门控、不再误报）。
   * 返回是否真打上了标。
   * r539 的 host 标沉淀（同刻 markUrl 清单/首片 host）自 r555 起废
   * 止：任务级双 403 证据只够判「这个任务此刻走浏览器上下文划算」，
   * 不够判「这个 host 只认浏览器门」——令牌/会话类站点个别片双 403
   * 与指纹门在旧门前同形，普通站因此被沉淀成永久 host 标、后续任
   * 务被快路径送进旁听（2026-12-10 13:36 真机 yd-jhph-hls 实证）。
   * host 标自此只由探针电池实证写入（见 CdpPassiveSniffer 探针落账
   * 的 r555 注与 BrowserGateHosts 文件头）。
   * r555 否决门：本任务普通路线（Aria2/原生/原生+会话头）已实际出
   * 过活（plainRouteProven）时不打标——系统性指纹门下普通路线全程
   * 零出活，出过活即证明双 403 是个别片的令牌/会话边缘失败，该片
   * 照旧走当场兜底各级（调用方按未打标原路走），整任务不进浏览器
   * 机制。jd60 式新任务首轮普通路线零出活，否决不触发、打标与
   * r513–r554 逐字一致。
   */
  private markBrowserOnlyTask(task: DownloadTaskInfo): boolean {
    if (this.plainRouteProven(task.id)) {
      if (!this.plainProofMarkDeniedLogged.has(task.id)) {
        this.plainProofMarkDeniedLogged.add(task.id);
        logWarn(`打标否决：任务 ${task.id} 虽有分片 Aria2 与原生均被 403，但普通路线本轮已实际出活（非系统性浏览器门，属个别片令牌/会话类失败），不打 browserOnly 标记、整任务保持直通链`);
      }
      return false;
    }
    this.browserOnlyTasks.add(task.id);
    // r555：复核中的任务在本轮真挣到标——复核就此转正收口
    this.restoredMarkTasks.delete(task.id);
    this.restoredMarkBatchRan.delete(task.id);
    const ids: Set<string> = this.loadBrowserOnlyMarks(task);
    if (!ids.has(task.id)) {
      ids.add(task.id);
      this.writeBrowserOnlyMarks(task);
    }
    return true;
  }

  /**
   * r539：start() 起步的 host 标记入场判定——任务未被任务级标记命中、
   * 但清单 host 命中全局 host 标记时，本轮按 hostGate 起步：清单跳过
   * Aria2/原生/原生+会话头与 uTLS 前置（fetchPlaylistText 内分流），
   * 分片跳过 Aria2 批量/原生兜底/独立 uTLS 级（fetchBatchSettled 与
   * fetchSegment 内分流），直入浏览器上下文（旁听热身 + 探针电池），
   * 由探针结论决定直拉接管还是纯旁听。命中只记一行，判读时与任务级
   * 恢复行区分开。
   */
  private restoreHostGateMark(task: DownloadTaskInfo): void {
    if (this.browserOnlyTasks.has(task.id) || this.hostGateTasks.has(task.id)) {
      return;
    }
    const host: string = BrowserGateHosts.hostOf(task.url);
    if (host.length > 0 && BrowserGateHosts.isMarked(host)) {
      this.hostGateTasks.add(task.id);
      logInfo(`HLS：任务 ${task.id} 命中 host 标记（${host}），跳过 Aria2/原生/uTLS 试错，直入旁听热身+探针流程`);
      // r555：host 已确认（探针实证级证据）时，复核中的落盘任务标
      // 一并转正——更强的 host 级证据在场，任务级复核没有再单独跑
      // 一批的必要（见 restoredMarkTasks 注）。
      if (this.restoredMarkTasks.has(task.id)) {
        this.restoredMarkTasks.delete(task.id);
        this.restoredMarkBatchRan.delete(task.id);
        this.browserOnlyTasks.add(task.id);
        logInfo(`HLS：任务 ${task.id} 的落盘 browserOnly 标记经 host 已确认标记转正，整段按已打标顺序起步`);
      }
    }
  }

  /**
   * r707：start() 起步把落盘的探针配方 seed 回 CdpPassiveSniffer 静态结论表。
   * 只 seed，不改 browserOnly/hostGate 集合——配方是「判读接管」的凭据，
   * 入口顺序仍由标记决定；批次边界 maybeStartTakeover 读到 verdict 即建
   * 接管状态（原样复用判读逻辑，含 r564 主机改写、r535 死亡分级）。
   * 读不到/老化由 loadTakeoverRecipe 兜底，全程不影响普通站点。
   */
  private restoreTakeoverRecipe(task: DownloadTaskInfo): void {
    const rec: PersistedTakeoverRecipe | null = this.loadTakeoverRecipe(task);
    if (!rec) {
      return;
    }
    CdpPassiveSniffer.seedVerdict(task.id, rec.verdict);
    this.restoredRecipeMarks.set(task.id, rec);
    logInfo(`HLS：任务 ${task.id} 从落盘恢复探针配方（P7=${rec.verdict.p7Status} P1=${rec.verdict.p1Status}，存于 ${new Date(rec.savedAt).toLocaleString()}），本轮免重跑探针直接判读接管`);
  }

  /**
   * r535：start() 起步恢复落盘标记——命中则本轮直接按已打标顺序起步
   * （清单 uTLS 前置、分片直走 uTLS，r534 口径），不再重付双 403 发现
   * 与退避的代价（2026-12-09 22:07 真机：重启续传先白等退避 3 分钟）。
   * r555：恢复改走复核——落盘标不再无条件全量信任（旧口径挣到的标
   * 里混有双 403 门误判的普通站任务）：命中先进 restoredMarkTasks
   * 待复核，第一批按直通链走、第二批起步按出活评估摘标或转正（见
   * restoredMarkTasks 与 fetchBatchSettled 入口的 r555 注）。同进程
   * 内已转正/已挣标的任务（browserOnlyTasks 已有）仍直接早退、不
   * 重复复核。
   */
  private restoreBrowserOnlyMark(task: DownloadTaskInfo): void {
    if (this.browserOnlyTasks.has(task.id)) {
      return;
    }
    if (this.loadBrowserOnlyMarks(task).has(task.id)) {
      this.restoredMarkTasks.add(task.id);
      logInfo(`HLS：任务 ${task.id} 的 browserOnly 标记已从落盘记录恢复，先入复核：第一批按直通链走，普通路线出活即摘标转直通、全灭则标记转正（r555）`);
    }
  }

  /**
   * r535：清掉任务的 browserOnly 落盘标记（下载完成时由 start() 调、
   * 任务被删时由 DownloadEngine.deleteTask 调）。内存集合不动——完成/
   * 删除后该任务不会在本进程内再跑，留着无副作用。
   */
  clearPersistedBrowserOnlyMark(task: DownloadTaskInfo): void {
    const ids: Set<string> = this.loadBrowserOnlyMarks(task);
    if (ids.delete(task.id)) {
      this.writeBrowserOnlyMarks(task);
    }
    // r707：任务完成/删除时一并清落盘探针配方（本方法正是这两个时机的
    // 统一清理入口），防陈旧配方在任务 id 复用时误导新任务。
    this.deleteTakeoverRecipe(task);
  }

  /** r707：接管配方落盘文件路径（任务输出目录，按任务 id 一份）。 */
  private static takeoverRecipePath(task: DownloadTaskInfo): string {
    return `${TempDirs.taskTempDir(task)}/.hls_takeover_recipe_${task.id}.json`;
  }

  /**
   * r707：落盘探针 P7/P1 配方——与 r539 verdict 逐字同结构，外加落盘时刻。
   * 只在 maybeStartTakeover 建成接管状态（探针实证 2xx）时写，探针不过/判死
   * 一律不落盘。写失败只影响重启提速、不影响本轮，静默（防刷屏）。
   */
  private persistTakeoverRecipe(task: DownloadTaskInfo, verdict: DiagTakeoverVerdict): void {
    try {
      const restored: PersistedTakeoverRecipe | undefined =
        this.restoredRecipeMarks.get(task.id);
      const sameVerdict: boolean = restored !== undefined &&
        restored.verdict === verdict;
      if (!sameVerdict) {
        this.restoredRecipeMarks.delete(task.id);
      }
      const rec: PersistedTakeoverRecipe = {
        taskId: task.id,
        savedAt: sameVerdict && restored ? restored.savedAt : Date.now(),
        verdict: verdict
      };
      const text: string = JSON.stringify(rec);
      if (new util.TextEncoder().encodeInto(text).length > 16384) {
        logWarn(`HLS：任务 ${task.id} 探针配方超过读端上限 16384 字节，不落盘并删除旧配方`);
        this.deleteTakeoverRecipe(task);
        return;
      }
      const f: fs.File = fs.openSync(HlsDownloader.takeoverRecipePath(task),
        fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.READ_WRITE);
      try {
        writeTextFully(f.fd, text);
      } finally {
        fs.closeSync(f);
      }
      logInfo(`HLS：任务 ${task.id} 探针配方已落盘（P7=${verdict.p7Status} P1=${verdict.p1Status}，重启后免重跑探针）`);
    } catch (e) {
      // 落盘失败只影响跨重启提速，本轮行为不变
    }
  }

  /**
   * r707：读回落盘配方——文件不在/内容坏/任务对不上/超过老化上限 → null。
   * 老化上限 24 小时：令牌/Cookie 时效远短于此，旧配方重启后撞 403 会走
   * 失效回退重跑探针；设上限只为防陈年配方长期误导，不当作判活依据。
   */
  private loadTakeoverRecipe(task: DownloadTaskInfo): PersistedTakeoverRecipe | null {
    try {
      const path: string = HlsDownloader.sidecarPathExisting(task,
        `.hls_takeover_recipe_${task.id}.json`);
      const st: fs.Stat = fs.statSync(path);
      if (st.size <= 0 || st.size > 16384) {
        return null;
      }
      const f: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY);
      let text: string = '';
      try {
        const buf: ArrayBuffer = new ArrayBuffer(st.size);
        readFullyExact(f.fd, buf);
        text = new util.TextDecoder().decodeToString(new Uint8Array(buf));
      } finally {
        fs.closeSync(f);
      }
      const rec = JSON.parse(text) as PersistedTakeoverRecipe;
      if (rec.taskId !== task.id || typeof rec.savedAt !== 'number' ||
        !rec.verdict || typeof rec.verdict.p7Status !== 'number' ||
        typeof rec.verdict.p1Status !== 'number' ||
        !rec.verdict.playerHeaders || typeof rec.verdict.utlsUa !== 'string' ||
        typeof rec.verdict.utlsReferer !== 'string' || typeof rec.verdict.utlsCookie !== 'string' ||
        typeof rec.verdict.playerHost !== 'string' || typeof rec.verdict.playlistHost !== 'string' ||
        typeof rec.verdict.probeSegIndex !== 'number') {
        return null;
      }
      if (Date.now() - rec.savedAt > 24 * 60 * 60 * 1000) {
        return null;
      }
      return rec;
    } catch (e) {
      return null;
    }
  }

  /** r707：删落盘配方（任务完成/删除/接管判死失效回退时调，删不掉不阻塞）。 */
  private deleteTakeoverRecipe(task: DownloadTaskInfo): void {
    this.restoredRecipeMarks.delete(task.id);
    try {
      fs.unlinkSync(HlsDownloader.takeoverRecipePath(task));
    } catch (e) {
      // 文件不在就不管
    }
    try {
      fs.unlinkSync(`${TempDirs.legacyDirOf(task)}/.hls_takeover_recipe_${task.id}.json`);
    } catch (e) {
      // 历史位置没有就不管
    }
  }

  /** r550：写盘真相旁路文件路径（任务输出目录，与暂存文件同口径）。 */
  private static writeTruthPath(task: DownloadTaskInfo): string {
    return `${TempDirs.taskTempDir(task)}/.hls_write_truth_${task.id}.json`;
  }

  /** r631：读既有旁路文件时新位置优先、历史平铺兜底 */
  private static sidecarPathExisting(task: DownloadTaskInfo, fileName: string): string {
    const fresh: string = `${TempDirs.taskTempDir(task)}/${fileName}`;
    try {
      if (fs.accessSync(fresh)) {
        return fresh;
      }
    } catch (e) {
      // 查不到走历史位置
    }
    return `${TempDirs.legacyDirOf(task)}/${fileName}`;
  }

  /**
   * r550：落盘写盘真相（顺序写盘成功后由 writeOneBuf 调，节流口径与
   * updateHlsProgress 相同——每写一片落一次）。写失败只打一次日志：
   * 真相缺失时续传校验会退回旧口径，不阻塞下载本身。
   */
  private persistWriteTruth(task: DownloadTaskInfo, writtenSegments: number,
    writtenBytes: number, playlistKey: string): void {
    const rec: HlsWriteTruth = {
      taskId: task.id,
      playlistKey: playlistKey,
      writtenSegments: writtenSegments,
      writtenBytes: writtenBytes
    };
    try {
      const text: string = JSON.stringify(rec);
      if (new util.TextEncoder().encodeInto(text).length > 4096) {
        if (!this.writeTruthWarned.has(task.id)) {
          this.writeTruthWarned.add(task.id);
          logWarn('写盘真相超过读端上限 4096 字节，不落盘并删除旧真相（本任务只记一次）');
        }
        this.deleteWriteTruth(task);
        return;
      }
      const f: fs.File = fs.openSync(HlsDownloader.writeTruthPath(task),
        fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.READ_WRITE);
      try {
        writeTextFully(f.fd, text);
      } finally {
        fs.closeSync(f);
      }
    } catch (e) {
      if (!this.writeTruthWarned.has(task.id)) {
        this.writeTruthWarned.add(task.id);
        logWarn(`写盘真相落盘失败（续传校验将退回旧口径，本任务只记一次）: ${(e as Error).message}`);
      }
    }
  }

  /** r550：读回写盘真相；文件不在/内容坏/任务对不上 → null（按无真相处理）。 */
  private loadWriteTruth(task: DownloadTaskInfo): HlsWriteTruth | null {
    try {
      const path: string = HlsDownloader.sidecarPathExisting(task,
        `.hls_write_truth_${task.id}.json`);
      const st: fs.Stat = fs.statSync(path);
      if (st.size <= 0 || st.size > 4096) {
        return null;
      }
      const f: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY);
      let text: string = '';
      try {
        const buf: ArrayBuffer = new ArrayBuffer(st.size);
        readFullyExact(f.fd, buf);
        text = new util.TextDecoder().decodeToString(new Uint8Array(buf));
      } finally {
        fs.closeSync(f);
      }
      const rec = JSON.parse(text) as HlsWriteTruth;
      if (rec.taskId !== task.id || typeof rec.writtenSegments !== 'number' ||
        typeof rec.writtenBytes !== 'number' || typeof rec.playlistKey !== 'string') {
        return null;
      }
      return rec;
    } catch (e) {
      return null;
    }
  }

  /** r550：删写盘真相文件（任务完成/删除/整任务重下时调，删不掉不阻塞）。 */
  private deleteWriteTruth(task: DownloadTaskInfo): void {
    try {
      fs.unlinkSync(HlsDownloader.writeTruthPath(task));
    } catch (e) {
      // 文件不在就不管
    }
    try {
      fs.unlinkSync(`${TempDirs.legacyDirOf(task)}/.hls_write_truth_${task.id}.json`);
    } catch (e) {
      // 历史位置没有就不管
    }
  }

  /**
   * r535：libfetcher 结果文本里 CERT_RELAXED: 1 的记账——Go 侧因坏边缘
   * 证书校验失败、跳过校验重试过。每任务只打一行明示日志（放宽校验是
   * 安全口径变化，必须出声、但不能逐片刷屏）。
   */
  private noteUtlsCertRelaxed(task: DownloadTaskInfo, resultText: string): void {
    if (this.utlsCertRelaxedLogged.has(task.id)) {
      return;
    }
    if (!/^CERT_RELAXED: 1$/m.test(resultText)) {
      return;
    }
    this.utlsCertRelaxedLogged.add(task.id);
    logWarn(`uTLS 直拉：证书校验失败后已跳过校验重试（CDN 坏边缘回的证书与目标域不符，Go 侧 CERT_RELAXED=1；本任务首次记录，后续不再重复）`);
  }

  /**
   * r534 抽出（原 r532/r533 在 fetchBatchSettled 批量池内的启动记账，语义
   * 不变）：uTLS 直拉级首次进入某任务时登记进度记账并打「本级启动」行；
   * 已登记则直接返回。本级只服务已打标任务，故同处打一行 r534 的直走
   * 说明（每任务每进程只打一次，与启动行同寿命）。
   */
  private ensureUtlsLevelStarted(task: DownloadTaskInfo): void {
    if (this.utlsStartedTasks.has(task.id)) {
      return;
    }
    this.utlsStartedTasks.add(task.id);
    const totalSegs: HlsSegment[] | undefined = this.playlistSegments.get(task.id);
    this.utlsProgress.set(task.id, {
      base: task.hlsDoneSegments,
      done: 0,
      startMs: Date.now(),
      total: totalSegs ? totalSegs.length : 0,
      completedLogged: false
    });
    logInfo(`uTLS 直拉：本级启动（任务 ${task.id}，共 ${totalSegs ? totalSegs.length : '?'} 片，并发 ${UTLS_CONCURRENCY} 路）`);
    logInfo(`uTLS 直拉：已打标任务直走本级（跳过 Aria2/原生/旁听）`);
  }

  /**
   * r534 抽出（原 r532/r533 在批量池 catch 内的计数/判死，语义逐字不变）：
   * uTLS 直拉级一片失败的统一处置——本级已被判死（BYTERANGE/桥不可用在
   * 判死点已打过日志）时不再计数；否则累计失败数，满 3 片判死本级并打
   * 放弃行，未满打单片回落行。判死标记只加不删（本进程内有效），这是
   * r534 旁听启动门的防环根基：判死后回落旁听、旁听失败再重试也不会
   * 让 uTLS 复活。
   * r535 死亡分级：计数只认「带 HTTP 状态的失败」（UtlsSegmentError 且
   * status>0——CDN 给了实答，如 403，说明指纹通道被门禁拒）；无状态的
   * 传输错误（证书已由 Go 侧放宽兜底、DNS/超时/连接类，及非
   * UtlsSegmentError 的本地异常）只打一行分级日志、该片照旧回落，
   * 不计判死——间歇性边缘故障不许再把整级一秒判死。
   */
  private noteUtlsSegmentFailure(task: DownloadTaskInfo, segIndex: number, err: Error): void {
    if (this.utlsDeadTasks.has(task.id)) {
      // 本级已被判死（判死日志已在判死点打过）：本片只回落，不再计数
      return;
    }
    const httpStatus: number = err instanceof UtlsSegmentError ? err.status : 0;
    if (httpStatus <= 0) {
      logWarn(`uTLS 直拉：分片 ${segIndex} 传输错误（${err.message}），不计本级判死，该片改走浏览器链`);
      return;
    }
    const fails: number = (this.utlsFailCounts.get(task.id) ?? 0) + 1;
    this.utlsFailCounts.set(task.id, fails);
    if (fails >= 3) {
      this.utlsDeadTasks.add(task.id);
      logWarn(`uTLS 直拉：分片 ${segIndex} 失败（${err.message}），累计 3 片失败，本级放弃（任务 ${task.id}），整级回落浏览器链`);
    } else {
      logWarn(`uTLS 直拉：分片 ${segIndex} 失败（${err.message}，本级累计失败 ${fails}/3），该片改走浏览器链`);
    }
  }

  /** r539：从错误信息里抠 HTTP 状态码（原生栈的失败消息带「HTTP 403」
   * 字样，与 is403 同口径）；抠不到回 0（无状态传输错误）。 */
  private static httpStatusOf(err: Error): number {
    const m: RegExpExecArray | null = /HTTP (\d{3})/.exec(err.message);
    return m ? parseInt(m[1], 10) : 0;
  }

  /**
   * r539：批次边界判读直拉接管——探针电池结论已存（CdpPassiveSniffer
   * 静态结论表）且本任务接管未判死、未在接管中时，按结论建接管状态：
   * P7 2xx → uTLS 路线（P7 配方）；否则 P1 2xx → 原生路线（P1 头表）；
   * 都不过 → 什么都不变（纯旁听走完，与旧行为一致）。建状态同刻收尾
   * 旁听会话（批次边界上没有在途 waitSegment，收尾不误伤等待者；会话
   * 已提前抄到的片都在 settledBufs/已落盘账上，不重不丢）。本函数在
   * fetchBatchSettled 的已打标/host 标记分支头部调用，同步、无 IO。
   */
  private maybeStartTakeover(task: DownloadTaskInfo, firstIndex: number): void {
    if (this.takeoverStates.has(task.id)) {
      return;
    }
    if (this.takeoverDeadTasks.has(task.id)) {
      // r552：判死不是终身——判死之后旁听重新热身跑出的新结论（落账
      // 时刻晚于判死时刻）证明路线可能已恢复，解除判死按新结论重新
      // 判读；仍是判死前那份旧结论时维持判死（防同轮用旧结论反复横
      // 跳，r539 口径不变）。2026-12-10 11:40 实证：接管三振里混着单
      // 片地址失效与一次 body 超时，路线本体是活的，旧口径下判死永
      // 不撤销、回前台续传只能掉进老逐片链撞浏览器分离终判 FAILED。
      const diedAt: number = this.takeoverDiedAtMs.get(task.id) ?? 0;
      const storedAt: number = CdpPassiveSniffer.verdictStoredAt(task.id);
      if (storedAt <= diedAt) {
        return;
      }
      this.takeoverDeadTasks.delete(task.id);
      this.takeoverDiedAtMs.delete(task.id);
      logInfo(`直拉接管：探针结论已在接管判死后刷新（新一轮热身结论），解除判死重新判读（任务 ${task.id}）`);
    }
    const verdict: DiagTakeoverVerdict | null = CdpPassiveSniffer.takeoverVerdict(task.id);
    if (!verdict) {
      return;
    }
    const is2xx = (status: number): boolean => status >= 200 && status < 300;
    let route: string = '';
    if (is2xx(verdict.p7Status)) {
      route = 'utls';
    } else if (is2xx(verdict.p1Status)) {
      route = 'native';
    }
    if (route.length === 0) {
      // 探针不过：结论已存但两条直拉路线都被实测拒——不接管、不再
      // 逐批重试判读（结论表不会变），纯旁听走完。
      // r552：同刻记判死时刻——日后若有更晚的新结论（如地址刷新后
      // 重探），仍可按 maybeStartTakeover 头部的对账复活，不被这份
      // 旧结论永久堵死。
      this.takeoverDeadTasks.add(task.id);
      this.takeoverDiedAtMs.set(task.id, Date.now());
      // r707：探针实证两路线都不过（含落盘恢复的那份已失效）——删盘，
      // 下次重启重跑探针，不再拿死结论反复判读。
      this.deleteTakeoverRecipe(task);
      logInfo(`直拉接管：探针结论 P7=${verdict.p7Status} P1=${verdict.p1Status}，两条直拉路线均未过，本任务纯旁听走完`);
      return;
    }
    if (route === 'utls') {
      // BYTERANGE 清单 uTLS 无 Range 手段：P1 也过就走原生路线，
      // 不过就干脆不接管（免得接管池首片即撞「直拉终止」白判死一次）
      const segs: HlsSegment[] | undefined = this.playlistSegments.get(task.id);
      if (segs && segs.length > 0 && segs[0].byteRange.length > 0) {
        if (is2xx(verdict.p1Status)) {
          route = 'native';
        } else {
          return;
        }
      }
    }
    // r564：播放器主机与清单主机不同时接管改打播放器主机（同路径同
    // query 只换 authority）——2026-12-11 FC2 实证清单主机对用户 IP
    // 聚合限速（爆发 184 片/分衰减到约 21 片/分、并发+对冲吃不穿），
    // 而播放器实际主机取片正常、探针 P1/P7 的 200 本就打在它上面。
    // 无观测主机或两者相同则 usePlayerHost=false，行为与 r563 一致。
    const allSegs: HlsSegment[] | undefined = this.playlistSegments.get(task.id);
    let playlistHost: string = verdict.playlistHost;
    if (playlistHost.length === 0 && allSegs && allSegs.length > 0) {
      const refSeg: HlsSegment = firstIndex < allSegs.length ? allSegs[firstIndex] : allSegs[0];
      playlistHost = BrowserGateHosts.hostOf(refSeg.uri);
    }
    const playerHost: string = verdict.playerHost;
    const usePlayerHost: boolean = playerHost.length > 0 && playlistHost.length > 0 &&
      playerHost !== playlistHost;
    const state: TakeoverState = {
      route: route,
      headers: route === 'native' ? verdict.playerHeaders : {},
      recipe: route === 'utls'
        ? { ua: verdict.utlsUa, referer: verdict.utlsReferer, cookie: verdict.utlsCookie }
        : null,
      p1Status: verdict.p1Status,
      p7Status: verdict.p7Status,
      startIndex: firstIndex,
      startedAt: Date.now(),
      done: 0,
      httpFails: 0,
      completedLogged: false,
      timedSegs: 0,
      segMsTotal: 0,
      segMsMax: 0,
      slowSegs: 0,
      bytesDone: 0,
      playerHost: playerHost,
      playlistHost: playlistHost,
      usePlayerHost: usePlayerHost,
      playerHttpFails: 0,
      playerTransportStreak: 0,
      // r588：起步即配置值（默认 8）；慢速均时减半与 429/503 降级
      // 仍会把 concurrency/concCap 压下去，保护口径不变
      concurrency: SettingsStore.getInstance().takeoverConcurrency,
      concConfig: SettingsStore.getInstance().takeoverConcurrency,
      concCap: SettingsStore.getInstance().takeoverConcurrency,
      rateSuccessStreak: 0,
      adaptSegs: 0,
      adaptMsTotal: 0,
      hostBreakers: new Map<string, HostBreaker>(),
      hedgeActive: 0,
      adaptLastChangeAt: 0,
      adaptLastDir: 0,
      eofTimes: [],
      eofPenaltyUntil: 0
    };
    this.takeoverStates.set(task.id, state);
    // r707：接管成立即落盘配方——这是探针实证（P7/P1 2xx）的可信样本，
    // 供本任务重启后续传直接复用。判死/完成时删盘（见 noteTakeoverFailure
    // 与 clearPersistedBrowserOnlyMark），不固化过期结论。
    this.persistTakeoverRecipe(task, verdict);
    const hostText: string = usePlayerHost
      ? `，host=${playerHost}（播放器主机，清单 ${playlistHost}）`
      : (playlistHost.length > 0 ? `，host=${playlistHost}` : '');
    logInfo(`直拉接管：探针结论 P7=${verdict.p7Status} P1=${verdict.p1Status}（探针目标第 ${verdict.probeSegIndex} 片），走${route === 'utls' ? 'uTLS 指纹' : '原生+播放器头'}路线，从第 ${firstIndex} 片起接管剩余分片${hostText}，旁听会话收尾`);
    // 有挂起片时保留会话给补片泵（同 fetchBatchSettled 批尾守卫）
    if ((this.parkedSegs.get(task.id)?.size ?? 0) === 0) {
      CdpPassiveSniffer.stopSession(task.id);
    } else {
      logInfo(`直拉接管：任务 ${task.id} 尚有 ${this.parkedSegs.get(task.id)?.size ?? 0} 片挂起，旁听会话保留给补片泵不收尾`);
    }
  }

  /** r564：接管当前实际打的主机（速率/完成行判读用）；未知回空串 */
  private static takeoverHostText(state: TakeoverState): string {
    const host: string = state.usePlayerHost ? state.playerHost : state.playlistHost;
    return host.length > 0 ? `，host=${host}` : '';
  }

  /**
   * r564：把分片 URL 的 authority 从清单主机改写到播放器主机（同
   * scheme、同路径、同 query），返回克隆分片（原分片对象不动——认领/
   * 写盘/暂存全按序号走，地址只在取片这一刻换）。分片主机不是清单
   * 主机（清单内混主机/已漂移）时不改写、回 null，调用方按原地址打。
   */
  private static rewriteSegHost(seg: HlsSegment, fromHost: string,
    toHost: string): HlsSegment | null {
    const m: RegExpExecArray | null = /^(https?:\/\/)([^/?#]+)([/?#].*)?$/i.exec(seg.uri);
    if (!m || m[2].toLowerCase() !== fromHost) {
      return null;
    }
    const clone: HlsSegment = new HlsSegment();
    clone.uri = `${m[1]}${toHost}${m[3] === undefined ? '' : m[3]}`;
    clone.duration = seg.duration;
    clone.keyUri = seg.keyUri;
    clone.keyIv = seg.keyIv;
    clone.keyMethod = seg.keyMethod;
    clone.index = seg.index;
    clone.byteRange = seg.byteRange;
    return clone;
  }

  /**
   * r539：接管池——与 r533 的 uTLS 工人池同构（r565 起自适应并发 2–8 路、游标取片、结果按
   * 序号回填 settledBufs），通道换成接管路线。单片失败不结算错误：
   * 先按死亡分级记账（noteTakeoverFailure，可能就此判死接管），该片
   * 进待回落清单由调用方走浏览器链（旁听续抄）；判死/暂停取消后未取
   * 的片整段回落/按取消结算，与 uTLS 池口径逐项一致。返回待回落的
   * 批内下标清单。
   */
  private async runTakeoverPool(task: DownloadTaskInfo, batch: HlsSegment[],
    settledBufs: (ArrayBuffer | null)[], settledErrs: (Error | null)[],
    onBytes: ((task: DownloadTaskInfo) => void) | undefined,
    state: TakeoverState): Promise<number[]> {
    const pendingIdx: number[] = [];
    let cursor: number = 0;
    HlsDownloader.takeoverPoolTasks.add(task.id);
    if (HlsDownloader.takeoverPoolTasks.size > 1) {
      // r609：新并行期判读——未打过，或单/空状态已超宽限（上一期
      // 真结束，含任务完成/暂停后另一任务迟到加入）才重新打
      const singleForMs: number = HlsDownloader.budgetSingleSinceMs > 0 ?
        Date.now() - HlsDownloader.budgetSingleSinceMs : 0;
      if (!HlsDownloader.budgetNotified ||
        singleForMs > HlsDownloader.BUDGET_RENOTIFY_GRACE_MS) {
        HlsDownloader.budgetNotified = true;
        logInfo(`直拉接管：${HlsDownloader.takeoverPoolTasks.size} 任务并行接管，全局预算生效（每任务有效并发减半、对冲收紧；本轮并行期只打一次）`);
      }
      HlsDownloader.budgetSingleSinceMs = 0;
    }
    // r563：同时在途对冲路数（本批内计数；批间串行结算，等价于
    // 本任务封顶）。对冲只在原请求超 TAKEOVER_HEDGE_AFTER_MS 未
    // 完成时起、每片至多 1 次，封顶防慢片成片时请求量翻倍失控。
    // r565：自适应并发在途闸门——工人循环开满上限个，实际同时取片
    // 数由 state.concurrency 卡住：降并发时在途片自然落定、闸门外
    // 工人轮询等待不再补片；升并发时等待工人在轮询间隔内补上。
    // 检查与 active++ 之间无 await，单线程下不会超发。
    let active: number = 0;
    const worker = async (): Promise<void> => {
      while (cursor < batch.length) {
        if (this.takeoverDeadTasks.has(task.id)) {
          while (cursor < batch.length) {
            pendingIdx.push(cursor);
            cursor++;
          }
          return;
        }
        if (this.cancelFlags.has(task.id) || this.pauseFlags.has(task.id)) {
          while (cursor < batch.length) {
            settledErrs[cursor] = new Error('ARIA2_CANCELLED: 下载已被暂停取消');
            cursor++;
          }
          return;
        }
        // r607：有效并发 = 基准（自适应值）经全局预算减半、再经 EOF
        // 惩罚 -2 后的闸门值；已在途请求不回收，新取片按此卡
        let effConc: number = HlsDownloader.takeoverPoolTasks.size > 1 ?
          Math.max(TAKEOVER_CONC_MIN, Math.ceil(state.concurrency / 2)) : state.concurrency;
        if (state.eofPenaltyUntil > Date.now()) {
          effConc = Math.max(TAKEOVER_CONC_MIN, effConc - 2);
        }
        if (active >= effConc) {
          await new Promise<void>((resolve: () => void): void => {
            setTimeout(resolve, 200);
          });
          continue;
        }
        active++;
        const idx: number = cursor;
        cursor++;
        const seg: HlsSegment = batch[idx];
        // r562：单片计时——桥（Go libfetcher）只回结果文本、无连接/
        // 首字节/读体分段计时，故记总耗时+host+状态+字节+尝试次数
        // （接管单片无重试，证书放宽重试在 Go 内、由 CERT_RELAXED
        // 另行记账）。慢片单独一行，正常片只进聚合（每 50 片速率行
        // 带均时/最大/慢片数），不刷屏。
        // r563：取片改竞速结构——原请求先跑，超 12 秒未完成且对冲（r565：并发 ≤2 时不对冲；r707：阈值 15→12 秒）
        // 名额未满时另起一路对冲（同片重复请求），先成功者胜、败者
        // 结果丢弃；两者皆败才按原请求错误记账（对冲不计三振）。
        // 两路都 deferAccounting（不自行计 downloadedSize/限速），
        // 胜者由本池统一记一次，防双写双计；对冲路临时文件带 _h
        // 后缀，与原请求互不踩踏。败者在后台自然落定（Go 侧无取消
        // 手段），其结算已被 handler 接住、无副作用。
        // r564：本片实际取片地址——改打播放器主机期把清单主机地址
        // 改写过去（原请求与对冲同址）；改写不成（混主机等）按原址。
        // usedPlayerHost 供失败分路线记账（见 noteTakeoverFailure）。
        let effSeg: HlsSegment = seg;
        let usedPlayerHost: boolean = false;
        if (state.usePlayerHost) {
          const rewritten: HlsSegment | null = HlsDownloader.rewriteSegHost(
            seg, state.playlistHost, state.playerHost);
          if (rewritten !== null) {
            effSeg = rewritten;
            usedPlayerHost = true;
          }
        }
        // r604：5xx 熔断闸门——冷却期/探针期新片等待不发请求；
        // 冷却到期首个工人认领探针（检查与认领同 tick，单线程安全）
        let isHostProbe: boolean = false;
        const effHost: string = hostnameOf(effSeg.uri);
        let breaker: HostBreaker | undefined = state.hostBreakers.get(effHost);
        if (!breaker) {
          breaker = { times: [], until: 0, level: 0, probing: false };
          state.hostBreakers.set(effHost, breaker);
        }
        while (breaker.until > Date.now() || breaker.probing) {
          if (this.cancelFlags.has(task.id) || this.pauseFlags.has(task.id) ||
            this.takeoverDeadTasks.has(task.id)) {
            break;
          }
          await new Promise<void>((resolve: () => void): void => {
            setTimeout(resolve, 500);
          });
        }
        if (this.cancelFlags.has(task.id) || this.pauseFlags.has(task.id) ||
          this.takeoverDeadTasks.has(task.id)) {
          settledErrs[idx] = new Error('ARIA2_CANCELLED: 下载已被暂停取消');
          active--;
          continue;
        }
        if (breaker.until > 0 && breaker.until <= Date.now() &&
          !breaker.probing) {
          breaker.probing = true;
          isHostProbe = true;
          logInfo(`直拉接管：主机 ${effHost} 5xx 熔断冷却到期，分片 ${seg.index} 单探针试探恢复`);
        }
        const segT0: number = Date.now();
        const fetchOnce = async (hedge: boolean): Promise<TakeoverFetchOutcome> => {
          try {
            let buf: ArrayBuffer;
            const authorizedHost: boolean = effHost === state.playerHost ||
              effHost === state.playlistHost || sameSiteUrl(task.url, effSeg.uri);
            if (state.route === 'utls' && state.recipe) {
              const recipe: UtlsRecipe = authorizedHost ? state.recipe :
                { ua: state.recipe.ua, referer: state.recipe.referer, cookie: '' };
              buf = await this.fetchSegmentViaUtls(task, effSeg, undefined, recipe,
                hedge ? '_h' : '', true);
            } else {
              const headers: Record<string, string> = authorizedHost ?
                state.headers : this.headersFor(task, effSeg.uri);
              buf = await this.fetchSegmentViaPlayerNative(task, effSeg, headers,
                undefined, true);
            }
            return { ok: true, buf: buf, err: null, who: hedge ? '对冲' : '原请求', ms: Date.now() - segT0 };
          } catch (e) {
            return {
              ok: false, buf: null,
              err: HttpClient.normalizeError(e as Object),
              who: hedge ? '对冲' : '原请求', ms: Date.now() - segT0
            };
          }
        };
        const origP: Promise<TakeoverFetchOutcome> = fetchOnce(false);
        let hedged: boolean = false;
        let outcome: TakeoverFetchOutcome | null = await Promise.race([
          origP,
          new Promise<null>((resolve: (v: null) => void): void => {
            setTimeout((): void => resolve(null),
              HlsDownloader.takeoverPoolTasks.size > 1 ? 20000 : TAKEOVER_HEDGE_AFTER_MS);
          })
        ]);
        if (outcome === null && state.concurrency > TAKEOVER_CONC_MIN &&
          state.hedgeActive < (HlsDownloader.takeoverPoolTasks.size > 1 ? 1 : TAKEOVER_HEDGE_MAX) &&
          !this.takeoverDeadTasks.has(task.id) &&
          !this.cancelFlags.has(task.id) && !this.pauseFlags.has(task.id)) {
          hedged = true;
          state.hedgeActive++;
          logInfo(`直拉接管对冲：分片 ${seg.index} 原请求已 ${Date.now() - segT0}ms 未完成，另起一路对冲（在途对冲 ${state.hedgeActive}/${HlsDownloader.takeoverPoolTasks.size > 1 ? 1 : TAKEOVER_HEDGE_MAX}）`);
          const hedgeP: Promise<TakeoverFetchOutcome> = fetchOnce(true);
          let hedgeRemaining: number = 2;
          const releaseHedge = (): void => {
            hedgeRemaining--;
            if (hedgeRemaining === 0) {
              state.hedgeActive--;
            }
          };
          origP.then(releaseHedge, releaseHedge);
          hedgeP.then(releaseHedge, releaseHedge);
          outcome = await new Promise<TakeoverFetchOutcome>(
            (resolve: (o: TakeoverFetchOutcome) => void): void => {
              let settled: boolean = false;
              let origOut: TakeoverFetchOutcome | null = null;
              let hedgeOut: TakeoverFetchOutcome | null = null;
              const onSettle = (o: TakeoverFetchOutcome): void => {
                if (settled) {
                  return;
                }
                if (o.who === '原请求') {
                  origOut = o;
                } else {
                  hedgeOut = o;
                }
                if (o.ok) {
                  settled = true;
                  resolve(o);
                } else if (origOut !== null && hedgeOut !== null) {
                  // 两者皆败：按原请求错误结算（对冲不计三振口径）
                  settled = true;
                  resolve(origOut);
                }
              };
              origP.then(onSettle);
              hedgeP.then(onSettle);
              // 暂停/取消时对冲一并收尾：不等在途两路落定，按取消
              // 结算本片（回落清单由调用方按暂停口径处置）；在途请求
              // 后台自然落定、结果丢弃。合成错误为传输类、不计判死，
              // 且下方失败分支见暂停标志时跳过记账直接回落。
              const tick = (): void => {
                if (settled) {
                  return;
                }
                if (this.cancelFlags.has(task.id) || this.pauseFlags.has(task.id)) {
                  settled = true;
                  logInfo(`直拉接管对冲：分片 ${seg.index} 随暂停/取消收尾，在途请求结果丢弃`);
                  resolve({
                    ok: false, buf: null,
                    err: new Error('ARIA2_CANCELLED: 下载已被暂停取消'),
                    who: '对冲收尾', ms: Date.now() - segT0
                  });
                  return;
                }
                setTimeout(tick, 500);
              };
              setTimeout(tick, 500);
            });
          logInfo(`直拉接管对冲：分片 ${seg.index} ${outcome.ok ? `胜者=${outcome.who}，耗时 ${outcome.ms}ms` : '两路皆败，按原请求错误回落'}`);
        } else if (outcome === null) {
          // r607：未起对冲的在途片也要响应暂停——旧口径裸 await 原请求，
          // 用户暂停后整批陪等最慢片自然落定（11:04:48 暂停、11:06:35
          // 才结算，单片 131s）。500ms 轮询暂停标志，先到按取消结算、
          // 在途请求后台落定结果丢弃（deferAccounting 无双计），与对冲
          // 收尾同口径
          outcome = await new Promise<TakeoverFetchOutcome>(
            (resolve: (o: TakeoverFetchOutcome) => void): void => {
              let settled: boolean = false;
              origP.then((o: TakeoverFetchOutcome): void => {
                if (!settled) {
                  settled = true;
                  resolve(o);
                }
              });
              const tick = (): void => {
                if (settled) {
                  return;
                }
                if (this.cancelFlags.has(task.id) || this.pauseFlags.has(task.id)) {
                  settled = true;
                  logInfo(`直拉接管：分片 ${seg.index} 随暂停/取消收尾，在途请求结果丢弃（不等慢片落定）`);
                  resolve({
                    ok: false, buf: null,
                    err: new Error('ARIA2_CANCELLED: 下载已被暂停取消'),
                    who: '暂停收尾', ms: Date.now() - segT0
                  });
                  return;
                }
                setTimeout(tick, 500);
              };
              setTimeout(tick, 500);
            });
        }
        // r602：EOF/连接复用类传输错误先直拉重试一次再退旁听——Go 侧
        // 已清池+新连接重试过一次仍 EOF，多半是切网瞬间网络未稳或边缘
        // 掐连接；App 侧隔 1 秒再试一次（池已被 Go 清过、新连接），
        // 成功即不进播放器主机连败账、不退旁听排队等扫掠。只认传输
        // 错误（状态 0）且文案含 EOF/reset/broken pipe 类，429/503 与
        // 实答失败不走这里（下方限速退避口径不变）。
        if (!outcome.ok && outcome.err !== null &&
          !this.cancelFlags.has(task.id) && !this.pauseFlags.has(task.id) &&
          !this.takeoverDeadTasks.has(task.id)) {
          const eofStatus: number = outcome.err instanceof UtlsSegmentError ?
            outcome.err.status : HlsDownloader.httpStatusOf(outcome.err);
          const eofMsg: string = outcome.err.message.toLowerCase();
          if (eofStatus === 0 &&
            (eofMsg.indexOf('unexpected eof') >= 0 ||
              eofMsg.indexOf('connection reset') >= 0 ||
              eofMsg.indexOf('broken pipe') >= 0 ||
              eofMsg.indexOf('connection closed') >= 0)) {
            // r607：连接池健康度记账——60s 内 EOF 满 3 次进 60s 惩罚期
            const eofNow: number = Date.now();
            state.eofTimes = state.eofTimes.filter((t: number): boolean => eofNow - t <= 60000);
            state.eofTimes.push(eofNow);
            if (state.eofTimes.length >= 3 && state.eofPenaltyUntil <= eofNow) {
              state.eofPenaltyUntil = eofNow + 60000;
              logWarn(`直拉接管：60s 内 EOF/连接类错误 ${state.eofTimes.length} 次，连接池健康度惩罚 60s（有效并发 -2，下限 ${TAKEOVER_CONC_MIN}）`);
            }
            logWarn(`直拉接管：分片 ${seg.index} EOF/连接类传输错误，1 秒后直拉重试一次（不退旁听）`);
            await new Promise<void>((resolve: () => void): void => {
              setTimeout(resolve, 1000);
            });
            if (!this.cancelFlags.has(task.id) && !this.pauseFlags.has(task.id)) {
              const eofRetryT0: number = Date.now();
              outcome = await fetchOnce(false);
              outcome.ms = Date.now() - eofRetryT0;
            }
          }
        }
        // r588：429/503 限速降级退避——上限立即降至 4 路（当前并发
        // 同步压到上限内），该片指数退避重试（1s 起翻倍封顶 30s，
        // 错误串带 Retry-After 秒数时从其值），至多重试 4 次；重试
        // 不走对冲（限速期不另起重复请求）。耗尽仍 429/503 才落到
        // 下方原口径回落旁听（本就不计判死）。暂停/取消即停重试。
        let rateRetry: number = 0;
        while (!outcome.ok && outcome.err !== null && rateRetry < TAKEOVER_RATE_RETRY_MAX &&
          !this.cancelFlags.has(task.id) && !this.pauseFlags.has(task.id) &&
          !this.takeoverDeadTasks.has(task.id)) {
          const st: number = outcome.err instanceof UtlsSegmentError ? outcome.err.status :
            HlsDownloader.httpStatusOf(outcome.err);
          if (st !== 429 && st !== 503) {
            break;
          }
          if (state.concCap > TAKEOVER_RATE_LIMIT_CAP) {
            state.concCap = TAKEOVER_RATE_LIMIT_CAP;
            if (state.concurrency > state.concCap) {
              state.concurrency = state.concCap;
            }
            logWarn(`直拉接管限速降级：分片 ${seg.index} HTTP ${st}，并发上限降至 ${state.concCap} 路（配置 ${state.concConfig}），退避重试`);
          }
          state.rateSuccessStreak = 0;
          rateRetry++;
          let backoffMs: number = Math.min(30000, 1000 * Math.pow(2, rateRetry - 1));
          const ra: RegExpExecArray | null = /retry-after[:\s]+(\d+)/i.exec(outcome.err.message);
          if (ra) {
            backoffMs = Math.max(backoffMs, Math.min(60000, parseInt(ra[1], 10) * 1000));
          }
          logWarn(`直拉接管限速退避：分片 ${seg.index} HTTP ${st}，${backoffMs}ms 后第 ${rateRetry}/${TAKEOVER_RATE_RETRY_MAX} 次重试`);
          await new Promise<void>((resolve: () => void): void => {
            setTimeout(resolve, backoffMs);
          });
          if (this.cancelFlags.has(task.id) || this.pauseFlags.has(task.id)) {
            break;
          }
          const retryT0: number = Date.now();
          outcome = await fetchOnce(false);
          outcome.ms = Date.now() - retryT0;
        }
        // r604：同主机 5xx 熔断与延后直拉重试——孤立 5xx 照旧回落
        // 旁听；窗口内满阈值熔断后，该片等冷却+探针序位直拉重试，
        // 不集中涌入旁听。探针片失败在此重新熔断（冷却翻倍）
        let breakerRetry: number = 0;
        while (!outcome.ok && outcome.err !== null &&
          breakerRetry < TAKEOVER_5XX_RETRY_MAX &&
          !this.cancelFlags.has(task.id) && !this.pauseFlags.has(task.id) &&
          !this.takeoverDeadTasks.has(task.id)) {
          const bst: number = outcome.err instanceof UtlsSegmentError ?
            outcome.err.status : HlsDownloader.httpStatusOf(outcome.err);
          if (bst < 500 || bst > 599 || bst === 503) {
            break;
          }
          const bNow: number = Date.now();
          breaker.times = breaker.times.filter(
            (t: number): boolean => bNow - t <= TAKEOVER_5XX_WINDOW_MS);
          breaker.times.push(bNow);
          if (breaker.times.length < TAKEOVER_5XX_THRESHOLD &&
            breaker.until <= bNow) {
            break;
          }
          if (breaker.until <= bNow) {
            breaker.level++;
            const coolMs: number = Math.min(TAKEOVER_5XX_COOLDOWN_MAX_MS,
              TAKEOVER_5XX_COOLDOWN_MS * Math.pow(2, breaker.level - 1));
            breaker.until = bNow + coolMs;
            logWarn(`直拉接管：同主机 5xx 熔断（${TAKEOVER_5XX_WINDOW_MS / 1000}s 内 ${breaker.times.length} 次，最新 HTTP ${bst}），暂停直拉 ${Math.round(coolMs / 1000)}s，失败片延后直拉重试不涌旁听（不计判死）`);
          }
          if (isHostProbe) {
            breaker.probing = false;
            isHostProbe = false;
            logWarn(`直拉接管：主机 ${effHost} 5xx 熔断探针失败（状态=${bst}），重新冷却 ${Math.round(Math.max(0, breaker.until - Date.now()) / 1000)}s 后再探`);
          }
          while (breaker.until > Date.now() || breaker.probing) {
            if (this.cancelFlags.has(task.id) || this.pauseFlags.has(task.id)) {
              break;
            }
            await new Promise<void>((resolve: () => void): void => {
              setTimeout(resolve, 500);
            });
          }
          if (this.cancelFlags.has(task.id) || this.pauseFlags.has(task.id)) {
            break;
          }
          if (!breaker.probing && breaker.until > 0) {
            breaker.probing = true;
            isHostProbe = true;
          }
          breakerRetry++;
          logInfo(`直拉接管：分片 ${seg.index} 熔断后直拉重试 ${breakerRetry}/${TAKEOVER_5XX_RETRY_MAX}`);
          const bRetryT0: number = Date.now();
          outcome = await fetchOnce(false);
          outcome.ms = Date.now() - bRetryT0;
        }
        if (isHostProbe) {
          breaker.probing = false;
          if (outcome.ok) {
            breaker.until = 0;
            breaker.times = [];
            if (breaker.level > 0) {
              breaker.level--;
            }
            logInfo('直拉接管：主机 5xx 熔断探针成功，恢复直拉（并发由自适应渐进）');
          }
        }
        const segMs: number = outcome.ms;
        state.timedSegs++;
        state.segMsTotal += segMs;
        if (segMs > state.segMsMax) {
          state.segMsMax = segMs;
        }
        if (outcome.ok && outcome.buf !== null) {
          const buf: ArrayBuffer = outcome.buf;
          if (segMs > TAKEOVER_SLOW_SEG_MS) {
            state.slowSegs++;
            logWarn(`直拉接管慢片：分片 ${seg.index} host=${BrowserGateHosts.hostOf(effSeg.uri)} 状态=2xx 字节=${buf.byteLength} 耗时=${segMs}ms 尝试=${hedged ? 2 : 1} 路线=${state.route === 'utls' ? 'uTLS 指纹' : '原生+播放器头'}`);
          }
          // r563：胜者统一记账（两路 fetch 均 deferAccounting）
          // r566：分片显示计数必须在 onBytes 事件之前回写、且不许排在
          // throttle 等待之后——旧序是 onBytes 先发（卡片按旧分片数重
          // 建）、noteDisplaySegment 又排在限速等待后，计数更新不触发
          // 任何渲染，只能等下一片事件顺带刷新，卡面分片数恒滞后一片
          // 以上；限速开启时等待可达数秒，滞后更久。新序：字节与分片
          // 数同点记账、再发事件，卡片一次重建两项都是新值
          task.downloadedSize += buf.byteLength;
          this.noteDisplaySegment(task, seg.index);
          if (onBytes) {
            onBytes(task);
          }
          await SpeedLimiter.getInstance().throttle(task.id, task.url, buf.byteLength);
          settledBufs[idx] = buf;
          if (usedPlayerHost) {
            // r564：播放器主机路线出活——其三振/连败账清零（见字段注）
            state.playerHttpFails = 0;
            state.playerTransportStreak = 0;
          }
          state.done++;
          state.bytesDone += buf.byteLength;
          // r588：限速降级恢复——连续成功满 20 片上限 +2（至配置值），
          // 当前并发若被压在上限下同步抬回上限（自适应评估仍可再压）
          if (state.concCap < state.concConfig) {
            state.rateSuccessStreak++;
            if (state.rateSuccessStreak >= TAKEOVER_RATE_RECOVER_EVERY) {
              state.rateSuccessStreak = 0;
              state.concCap = Math.min(state.concConfig, state.concCap + 2);
              if (state.concurrency < state.concCap) {
                state.concurrency = state.concCap;
              }
              logInfo(`直拉接管限速恢复：连续成功 ${TAKEOVER_RATE_RECOVER_EVERY} 片，并发上限恢复至 ${state.concCap} 路（配置 ${state.concConfig}）`);
            }
          }
          const elapsedMs: number = Date.now() - state.startedAt;
          if (state.done === 1) {
            logInfo(`直拉接管：首片成功（分片 ${seg.index}，${buf.byteLength} 字节）`);
          } else if (state.done % 50 === 0) {
            const rate: string = elapsedMs > 0 ? (state.done / (elapsedMs / 60000)).toFixed(1) : '?';
            const avgMs: number = state.timedSegs > 0 ? Math.round(state.segMsTotal / state.timedSegs) : 0;
            // r607：并发字段区分基准/生效——预算或 EOF 惩罚在场时打
            // 「并发 基准8/生效4」，否则单值（旧口径预算生效仍打 8 误导）
            let effNow: number = HlsDownloader.takeoverPoolTasks.size > 1 ?
              Math.max(TAKEOVER_CONC_MIN, Math.ceil(state.concurrency / 2)) : state.concurrency;
            if (state.eofPenaltyUntil > Date.now()) {
              effNow = Math.max(TAKEOVER_CONC_MIN, effNow - 2);
            }
            const concText: string = effNow !== state.concurrency ?
              `并发 基准${state.concurrency}/生效${effNow}` : `并发 ${state.concurrency}`;
            logInfo(`直拉接管：已接管 ${state.done} 片（本段速率 ${rate} 片/分，路线 ${state.route === 'utls' ? 'uTLS 指纹' : '原生+播放器头'}，${concText}，单片均时 ${avgMs}ms 最大 ${state.segMsMax}ms 慢片 ${state.slowSegs}/${state.timedSegs}${HlsDownloader.takeoverHostText(state)}）`);
          }
        } else {
          const err: Error = outcome.err !== null ? outcome.err : new Error('接管取片失败（无错误详情）');
          if (segMs > TAKEOVER_SLOW_SEG_MS) {
            state.slowSegs++;
            const st: number = err instanceof UtlsSegmentError ? err.status :
              HlsDownloader.httpStatusOf(err);
            logWarn(`直拉接管慢片：分片 ${seg.index} host=${BrowserGateHosts.hostOf(effSeg.uri)} 状态=${st > 0 ? st : '传输错误'} 字节=0 耗时=${segMs}ms 尝试=${hedged ? 2 : 1} 路线=${state.route === 'utls' ? 'uTLS 指纹' : '原生+播放器头'} 错误=${err.message}`);
          }
          // 暂停/取消收尾的合成取消错误不记账、不判死，直接回落
          // （调用方见暂停标志按取消结算，与工人取片前检查同口径）
          if (!(this.cancelFlags.has(task.id) || this.pauseFlags.has(task.id))) {
            this.noteTakeoverFailure(task, state, seg.index, err, usedPlayerHost);
          }
          pendingIdx.push(idx);
        }
        // r565：自适应并发评估——每结算约 20 片看单片均时：>6 秒降档
        // （r602 起每次 -2、下限 2）、<2.5 秒 +2（上限 concCap），
        // 中间带不动；窗口每轮清零重计，调整才打日志。
        // r602：传输错误失败片（状态 0，EOF 等连接事故）不进样本——
        // 2026-12-14 真机切网 EOF 片单片 12–14 秒把均时顶到 7732ms、
        // 并发 8→4，下一窗口又 6183ms 降到 2，限速假设被连接事故
        // 污染。成功片与服务器实答失败（429/503 等）照常计样本。
        const adaptStatus: number = outcome.ok ? 200 :
          (outcome.err instanceof UtlsSegmentError ? outcome.err.status :
            (outcome.err !== null ? HlsDownloader.httpStatusOf(outcome.err) : 0));
        if (outcome.ok || adaptStatus !== 0) {
          state.adaptSegs++;
          state.adaptMsTotal += segMs;
        }
        if (state.adaptSegs >= TAKEOVER_ADAPT_EVERY) {
          const adaptAvgMs: number = Math.round(state.adaptMsTotal / state.adaptSegs);
          const oldConc: number = state.concurrency;
          let adaptDir: number = 0;
          if (adaptAvgMs > TAKEOVER_ADAPT_SLOW_AVG_MS && oldConc > TAKEOVER_CONC_MIN) {
            adaptDir = -1;
          } else if (adaptAvgMs < TAKEOVER_ADAPT_FAST_AVG_MS && oldConc < state.concCap) {
            adaptDir = 1;
          }
          // r604 滞回：最小驻留内不调（极端慢 >10s 降档除外）；
          // 60s 内反向须极端均时，防慢片/快片交替引发 8↔6 震荡
          if (adaptDir !== 0 && state.adaptLastChangeAt > 0) {
            const sinceChange: number = Date.now() - state.adaptLastChangeAt;
            const extreme: boolean = adaptDir > 0 ?
              adaptAvgMs < TAKEOVER_ADAPT_REVERSE_FAST_MS :
              adaptAvgMs > TAKEOVER_ADAPT_REVERSE_SLOW_MS;
            if (sinceChange < TAKEOVER_ADAPT_DWELL_MS && !extreme) {
              adaptDir = 0;
            } else if (sinceChange < TAKEOVER_ADAPT_REVERSE_MS &&
              state.adaptLastDir !== 0 && adaptDir !== state.adaptLastDir && !extreme) {
              adaptDir = 0;
            }
          }
          if (adaptDir < 0) {
            state.concurrency = Math.max(TAKEOVER_CONC_MIN, oldConc - 2);
          } else if (adaptDir > 0) {
            state.concurrency = Math.min(state.concCap, oldConc + 2);
          }
          if (state.concurrency !== oldConc) {
            state.adaptLastChangeAt = Date.now();
            state.adaptLastDir = adaptDir;
            logInfo(`直拉接管自适应并发：${oldConc}→${state.concurrency}（近 ${state.adaptSegs} 片单片均时 ${adaptAvgMs}ms，已接管 ${state.done} 片）`);
          }
          state.adaptSegs = 0;
          state.adaptMsTotal = 0;
        }
        active--;
      }
    };
    const workers: Promise<void>[] = [];
    // r565：工人循环开满上限，实际在途由 state.concurrency 闸门卡
    const workerCount: number = Math.min(state.concConfig, batch.length);
    for (let w = 0; w < workerCount; w++) {
      workers.push(worker());
    }
    try {
      await Promise.all(workers);
    } finally {
      // r609：异常/暂停/取消都必须出池——旧口径 Promise.all 抛错时
      // delete 不执行，任务永久占池：后续单任务也被减半、去重标志
      // 永不清。回落 ≤1 只记时刻不清账，宽限判读见入池处
      HlsDownloader.takeoverPoolTasks.delete(task.id);
      if (HlsDownloader.takeoverPoolTasks.size <= 1 &&
        HlsDownloader.budgetSingleSinceMs === 0) {
        HlsDownloader.budgetSingleSinceMs = Date.now();
      }
    }
    // 接管段收尾行：本批是整片的最后一批且无回落片时打一次（总片数、
    // 接管片数、本段平均速率），与旁听/独立 uTLS 级的完成行对齐判读
    if (pendingIdx.length === 0 && !state.completedLogged &&
      !this.takeoverDeadTasks.has(task.id)) {
      const segs: HlsSegment[] | undefined = this.playlistSegments.get(task.id);
      if (segs && segs.length > 0 && batch[batch.length - 1].index >= segs.length - 1) {
        state.completedLogged = true;
        const elapsedMs: number = Date.now() - state.startedAt;
        const rate: string = elapsedMs > 0 ? (state.done / (elapsedMs / 60000)).toFixed(1) : '?';
        logInfo(`直拉接管：整片完成（接管共下 ${state.done} 片，用时 ${Math.round(elapsedMs / 1000)} 秒，平均 ${rate} 片/分${HlsDownloader.takeoverHostText(state)}）`);
      }
    }
    return pendingIdx;
  }

  /**
   * r539：接管一片失败的统一处置——与独立 uTLS 级同款死亡分级：
   * 「直拉终止」（BYTERANGE/桥不可用，接管路线结构性不可用）立即判死；
   * 带 HTTP 状态的失败累计、满 3 判死；无状态传输错误只回落该片、
   * 不计数。判死同刻删状态、打「直拉接管失败，退回旁听」行，后续
   * 批次由 fetchBatchSettled 直接走浏览器链（旁听按已下集合续抄）。
   * r553：三振改分性质——旧口径把所有带状态的失败一并累计，两次误杀
   * 健康路线（2026-12-10 全程审计）：11:40 的三振是「854 片 404（单
   * 片地址死）+ 1069 片 520（服务器错误）+ 一次 body write 超时」、
   * 12:00 是三次 body write EOF（经 r553 构造点归类修正后记传输错
   * 误）。新分类表（与日志实际错误串逐类对应）：
   * - 计判死（门控类）：服务器实答 HTTP 403——指纹/头表路线被门
   *   拒绝，路线本身走不通；累计满 3 才判死（口径不变）。
   * - 不计（单片 HTTP 类）：服务器实答的其余状态（404 单片地址已
   *   死、520/5xx 服务器错误、3xx 等）——只说明这一片的地址/副本
   *   有问题，只降级该片（退回旁听/挂起补抓），不碰路线状态。
   * - 不计（传输类）：状态 0——EOF、body write 超时/取消、连接/
   *   DNS/证书错误、空文件等没拿到完整应答的失败，同上只降级。
   * - 立即判死（结构性）：「直拉终止」（BYTERANGE/桥不可用），不变。
   */
  private noteTakeoverFailure(task: DownloadTaskInfo, state: TakeoverState,
    segIndex: number, err: Error, usedPlayerHost: boolean = false): void {
    if (this.takeoverDeadTasks.has(task.id)) {
      return;
    }
    const fatal: boolean = err.message.indexOf('直拉终止') >= 0;
    const httpStatus: number = fatal ? -1 :
      (err instanceof UtlsSegmentError ? err.status : HlsDownloader.httpStatusOf(err));
    // r564：播放器主机路线的失败单独记账——判死只回落清单主机继续
    // 接管（不进 takeoverDeadTasks、不碰 host 标记、清单路线的
    // httpFails 不受污染）；结构性 fatal 与主机无关，仍按原口径判死
    // 接管。单片非 403 实答证明主机可达，清传输连败账、只降级该片。
    if (usedPlayerHost && state.usePlayerHost && !fatal) {
      if (httpStatus === 403) {
        state.playerHttpFails++;
        state.playerTransportStreak = 0;
        if (state.playerHttpFails >= 3) {
          state.usePlayerHost = false;
          logWarn(`直拉接管：播放器主机 ${state.playerHost} 路线门控类失败累计 3 次，该路线判死，回落清单主机 ${state.playlistHost} 继续接管（不退回旁听）`);
        } else {
          logWarn(`直拉接管：分片 ${segIndex} 播放器主机 ${state.playerHost} 失败（${err.message}，该路线门控类累计 ${state.playerHttpFails}/3），该片退回旁听`);
        }
        return;
      }
      if (httpStatus === 0) {
        state.playerTransportStreak++;
        if (state.playerTransportStreak >= 6) {
          state.usePlayerHost = false;
          logWarn(`直拉接管：播放器主机 ${state.playerHost} 传输错误连败 6 片，判该主机不可达，回落清单主机 ${state.playlistHost} 继续接管（不退回旁听）`);
        } else {
          logWarn(`直拉接管：分片 ${segIndex} 播放器主机 ${state.playerHost} 传输错误（${err.message}，连败 ${state.playerTransportStreak}/6），不计判死，该片退回旁听`);
        }
        return;
      }
      state.playerTransportStreak = 0;
      logWarn(`直拉接管：分片 ${segIndex} 单片 HTTP ${httpStatus} 失败（${err.message}），不计判死，该片退回旁听`);
      return;
    }
    if (!fatal && httpStatus !== 403) {
      if (httpStatus > 0) {
        logWarn(`直拉接管：分片 ${segIndex} 单片 HTTP ${httpStatus} 失败（${err.message}），不计判死，该片退回旁听`);
      } else {
        logWarn(`直拉接管：分片 ${segIndex} 传输错误（${err.message}），不计判死，该片退回旁听`);
      }
      return;
    }
    if (!fatal) {
      state.httpFails++;
      if (state.httpFails < 3) {
        logWarn(`直拉接管：分片 ${segIndex} 失败（${err.message}，门控类累计 ${state.httpFails}/3），该片退回旁听`);
        return;
      }
    }
    this.takeoverDeadTasks.add(task.id);
    this.takeoverDiedAtMs.set(task.id, Date.now());
    this.takeoverStates.delete(task.id);
    // r707：失效回退——这条配方（可能是上轮落盘恢复的）撞 HTTP 403 实答判死，
    // 说明令牌/指纹门已变，删盘让下次重启重新跑探针挣新配方，不复用死结论。
    this.deleteTakeoverRecipe(task);
    logWarn(`直拉接管失败，退回旁听：${err.message}（任务 ${task.id}，接管已下 ${state.done} 片，剩余分片由旁听按已下集合续抄）`);
  }

  /**
   * r539：经「原生 + 播放器头表」拉一个分片（直拉接管的 native 路线）：
   * 头表 = 探针 P1 的全量复刻表逐字（diagRecordFrom 的 'all' 产物，
   * 已剔原生栈不许设的头），不掺 sessionHeadersFor 的任何东西——P1
   * 与 P0 的实测差异正可能藏在头表构成里，接管必须与探针逐项同口径
   * 才算数。进度累加/失败扣回/限速与 fetchSegmentViaSessionNative
   * 同口径；BYTERANGE 走 fetchRange。失败抛错由接管池按状态分级。
   */
  private async fetchSegmentViaPlayerNative(task: DownloadTaskInfo, seg: HlsSegment,
    headers: Record<string, string>,
    onBytes?: (task: DownloadTaskInfo) => void,
    deferAccounting: boolean = false): Promise<ArrayBuffer> {
    // r563：deferAccounting（接管池竞速调用）时不自行计
    // downloadedSize/限速——原请求与对冲两路并跑，自行记账会双计，
    // 改由接管池在胜者确定后统一记一次。进度由逐片跳变（与 uTLS
    // 路线同口径）。
    let lastReceived: number = 0;
    let counted: number = 0;
    try {
      let buf: ArrayBuffer;
      if (seg.byteRange.length > 0) {
        const parts: string[] = seg.byteRange.split('@');
        const len: number = parseInt(parts[0], 10);
        const off: number = parts.length > 1 ? parseInt(parts[1], 10) : 0;
        if (isNaN(len) || isNaN(off) || len <= 0 || off < 0) {
          throw new Error(`分片 BYTERANGE 非法: ${seg.byteRange}`);
        }
        buf = await HlsDownloader.fetchRangeExact(seg.uri, off, off + len - 1, headers);
        if (!deferAccounting) {
          counted += buf.byteLength;
          task.downloadedSize += buf.byteLength;
          if (onBytes) {
            onBytes(task);
          }
        }
      } else {
        buf = await HttpClient.fetchArrayBufferWithProgress(seg.uri, headers,
          (received: number): void => {
            const delta: number = received - lastReceived;
            lastReceived = received;
            if (delta > 0 && !deferAccounting) {
              counted += delta;
              task.downloadedSize += delta;
              if (onBytes) {
                onBytes(task);
              }
            }
          });
        if (!deferAccounting && buf.byteLength > lastReceived) {
          counted += buf.byteLength - lastReceived;
          task.downloadedSize += buf.byteLength - lastReceived;
          if (onBytes) {
            onBytes(task);
          }
        }
      }
      if (!deferAccounting) {
        await SpeedLimiter.getInstance().throttle(task.id, task.url, buf.byteLength);
      }
      this.noteSegBodySource(task, seg.index, '接管-原生+播放器头');
      return buf;
    } catch (e) {
      if (!deferAccounting) {
        task.downloadedSize = Math.max(0, task.downloadedSize - counted);
      }
      throw HttpClient.normalizeError(e as Object);
    }
  }

  /**
   * r534：单片路径（fetchSegment、fetchSegmentAfterAria2 尾巴）用的
   * uTLS 直拉入口：与批量池同一套启动记账与失败计数/判死（共用上面两个
   * 小函数），成功返回缓冲；失败先计数（可能就此判死本级）再把原错误
   * 抛回调用方，由调用方按各自原口径回落浏览器链/兜底各级。
   */
  private async fetchSegmentViaUtlsCounted(task: DownloadTaskInfo, seg: HlsSegment,
    onBytes?: (task: DownloadTaskInfo) => void): Promise<ArrayBuffer> {
    this.ensureUtlsLevelStarted(task);
    try {
      return await this.fetchSegmentViaUtls(task, seg, onBytes);
    } catch (e) {
      const err: Error = HttpClient.normalizeError(e as Object);
      this.noteUtlsSegmentFailure(task, seg.index, err);
      throw err;
    }
  }

  /**
   * r532：经「uTLS 直拉」拉一个分片（libfetcher.so，Chrome_152 指纹）：
   * Go 侧把正文流式写到任务目录下的临时文件，本级读回成 ArrayBuffer 后
   * 删临时文件——与旁听级「落盘→读回→删」完全同口径，返回的缓冲走
   * start() 既有写盘/解密/计数流程，下游一行不改。进度与限速口径同
   * fetchSegmentViaPassiveSniff（拿到整片一次计入）。头用任务现行会话头
   * （sessionHeadersFor，与探针 P0 同源：实时 Cookie + 任务 Referer +
   * 浏览器 UA）。失败一律抛错，由 fetchBatchSettled 的工人池（r533 起
   * 4 路并发）按「累计 3 片放弃本级」处置；BYTERANGE 分片本级无 Range 手段，直接
   * 判死本级（同旁听口径）。
   */
  private async fetchSegmentViaUtls(task: DownloadTaskInfo, seg: HlsSegment,
    onBytes?: (task: DownloadTaskInfo) => void, recipe?: UtlsRecipe,
    tmpSuffix: string = '', deferAccounting: boolean = false): Promise<ArrayBuffer> {
    // r563：tmpSuffix/deferAccounting 供接管池对冲竞速——对冲路临时
    // 文件带 _h 后缀防与原请求同名踩踏；deferAccounting 时不自行计
    // downloadedSize/限速，由接管池在胜者确定后统一记一次。
    if (seg.byteRange.length > 0) {
      // r539：接管路线调用时不许顺手判死独立 uTLS 级（语义不同）——只抛
      // 「直拉终止」错误，接管池据此立即判死接管、整段退回旁听。
      if (!recipe) {
        this.utlsDeadTasks.add(task.id);
        logWarn(`uTLS 直拉：BYTERANGE 分片不走本级，本级判死（任务 ${task.id}），整段回落浏览器链`);
      }
      throw new Error('uTLS 直拉终止：BYTERANGE 分片不走本级（FetchToFile 不带 Range）');
    }
    const bridge: typeof import('./UtlsProbeBridge') | null = await HlsDownloader.getUtls();
    if (!bridge) {
      if (!recipe) {
        this.utlsDeadTasks.add(task.id);
        logWarn(`uTLS 直拉：桥不可用，本级判死（任务 ${task.id}），整段回落浏览器链`);
      }
      throw new Error('uTLS 直拉终止：桥加载失败');
    }
    // r539：带配方时（直拉接管的 uTLS 路线）按 P7 探针的逐项口径发
    //（播放器实际 UA/Referer + P0 存量 Cookie），不走现行会话头；
    // 配方 Referer 为空才退回任务 Referer。不带配方 = 独立 uTLS 级的
    // 现行口径，一字不变。
    let ua: string;
    let cookie: string;
    let referer: string;
    if (recipe) {
      ua = recipe.ua;
      cookie = recipe.cookie;
      referer = recipe.referer.length > 0 ? recipe.referer : task.referer;
    } else {
      const session: SessionHeaderSet = this.sessionHeadersFor(task, seg.uri);
      ua = session.headers['User-Agent'] ?? '';
      cookie = session.headers['Cookie'] ?? '';
      referer = task.referer;
    }
    const tmpPath: string = `${TempDirs.taskTempDir(task)}/.hls_utls_seg_${task.id}_${seg.index}${tmpSuffix}_${Date.now()}_${++HlsDownloader.fetchTmpSeq}.tmp`;
    const segStartMs: number = Date.now();
    const text: string = await bridge.utlsFetchToFileText(seg.uri, referer, cookie, ua, tmpPath);
    // r535：Go 侧证书放宽过（CERT_RELAXED: 1）先记账（每任务一行明示）
    this.noteUtlsCertRelaxed(task, text);
    // r602：Go 侧 EOF 新连接重试过（RETRIED_EOF: 1）留痕——判读切网/
    // 池失效是否被当场救回（成功与否看紧随的 STATUS 结算）
    if (/^RETRIED_EOF: 1$/m.test(text)) {
      logInfo(`uTLS 直拉：分片 ${seg.index} 撞连接复用类错误（EOF 等），Go 侧已清池并以新连接重试一次`);
    }
    const statusMatch: RegExpExecArray | null = /^STATUS: (\d+)$/m.exec(text);
    const status: number = statusMatch ? parseInt(statusMatch[1], 10) : -1;
    const errMatch: RegExpExecArray | null = /^ERROR: (.*)$/m.exec(text);
    if (status < 200 || status >= 300 || errMatch) {
      // 失败不留临时文件（Go 侧失败时本就不落盘；这里再兜一手）
      try {
        if (fs.accessSync(tmpPath)) {
          fs.unlinkSync(tmpPath);
        }
      } catch (e) {
        // 临时文件不在就不管
      }
      const reason: string = errMatch ? errMatch[1] :
        (status > 0 ? `HTTP ${status}` : '结果文本无 STATUS 行');
      // r553：状态归类修正——Go 侧（FetchToFile）的 ERROR 行有两种来
      // 源：服务器真应答了错误状态时，ERROR 恒为「http status <code>」
      // （与 STATUS 行同值，见 tools 侧 main.go 的非 2xx 分支）；其余
      // ERROR（body write/read、连接、超时等）都是传输错误，哪怕
      // STATUS 行已经是 200（正文写盘中途断流）。旧口径只看
      // STATUS>0 就记 HTTP 状态：STATUS:200 +「body write:
      // unexpected EOF」被记成 HTTP 失败、计入各级判死（2026-12-10
      // 12:00 EOF 三连误杀接管实证）。归类改为：只有「http status
      // <code>」型 ERROR（或无 ERROR 行的纯状态失败）才算服务器实
      // 答、带状态；其余一律记 0（传输错误、不计判死）。
      const httpAnswered: boolean = errMatch
        ? errMatch[1] === `http status ${status}`
        : status > 0;
      throw new UtlsSegmentError(`uTLS 直拉分片失败: ${reason}`,
        httpAnswered && status > 0 ? status : 0);
    }
    // 读 Go 侧落下的分片文件（与旁听级同口径：读完删临时文件）
    const stat: fs.Stat = fs.statSync(tmpPath);
    if (stat.size <= 0) {
      try { fs.unlinkSync(tmpPath); } catch (e) { /* 不存在 */ }
      throw new Error('uTLS 直拉：落盘的分片是空文件');
    }
    const f: fs.File = fs.openSync(tmpPath, fs.OpenMode.READ_ONLY);
    let buf: ArrayBuffer;
    try {
      buf = new ArrayBuffer(stat.size);
      readFullyExact(f.fd, buf);
    } finally {
      fs.closeSync(f);
    }
    try {
      fs.unlinkSync(tmpPath);
    } catch (e2) {
      // 临时文件删不掉也不阻塞
    }
    if (!deferAccounting) {
      task.downloadedSize += buf.byteLength;
      if (onBytes) {
        onBytes(task);
      }
      await SpeedLimiter.getInstance().throttle(task.id, task.url, buf.byteLength);
    }
    // 本级进度记账：首片成功行、每 50 片速率行、整片完成行。
    // r539：接管路线（带配方）不进这套记账——它有自己的接管进度行，
    // 混进来会把「uTLS 直拉级」的速率/完成判读搅乱。
    const prog: UtlsLevelProgress | undefined = this.utlsProgress.get(task.id);
    if (prog && !recipe) {
      prog.done++;
      const elapsedMs: number = Date.now() - prog.startMs;
      if (prog.done === 1) {
        logInfo(`uTLS 直拉：首片成功（分片 ${seg.index}，${buf.byteLength} 字节，本片用时 ${Date.now() - segStartMs}ms）`);
      }
      if (prog.done % 50 === 0) {
        const rate: string = elapsedMs > 0 ? (prog.done / (elapsedMs / 60000)).toFixed(1) : '?';
        const totalText: string = prog.total > 0 ? `${prog.total}` : '?';
        logInfo(`uTLS 直拉：进度 ${prog.base + prog.done}/${totalText}（本级速率 ${rate} 片/分）`);
      }
      if (!prog.completedLogged && prog.total > 0 && prog.base + prog.done >= prog.total) {
        prog.completedLogged = true;
        const rate: string = elapsedMs > 0 ? (prog.done / (elapsedMs / 60000)).toFixed(1) : '?';
        logInfo(`uTLS 直拉：整片完成（本级共下 ${prog.done} 片，用时 ${Math.round(elapsedMs / 1000)} 秒，平均 ${rate} 片/分）`);
      }
    }
    this.noteSegBodySource(task, seg.index, recipe ? '接管-uTLS 指纹' : 'uTLS 直拉');
    return buf;
  }

  /**
   * r544：挂起补片专用链（全程经常驻宿主，用户停在任何页面都能真执行）：
   * 宿主旁听 → 宿主 CDP → 宿主 fetch。
   * 为什么不用 fetchSegmentViaBrowserChain（r543 补片原路）：那条链的
   * 后三级（WebView 下载 / 浏览器页 CDP / WebView fetch）全绑浏览器页
   * 控制器——浏览器页不在时控制器为 null，WebView 下载与 fetch 两级
   * 0ms 抛「WebView 未就绪」、CDP 级被 isAvailable 直接跳过；链首旁听
   * 级又被 r534 启动门挡住（已打标 + uTLS/接管未判死时，逐片回落不许
   * 起旁听会话）。2026-12-10 08:53 真机实证：用户前台停在日志页，补片
   * 每 2 秒一轮全是 0ms 秒败。补片是任务的终局回落、不是逐片回落，起
   * 旁听会话正是题中之义，故这里直调旁听级、不经那道门（旁听本级已
   * 判死的任务仍跳过）。CDP/fetch 两级要页面上下文：无旁听会话时先把
   * 任务来源页载入宿主（与清单宿主链同款前置）；有会话时宿主页已是来
   * 源页（引擎串行，会话只会是本任务的）。各级成败都打日志，真机一眼
   * 可辨补片走的哪条路、是不是真在执行。
   * r546：新增第二个调用方——浏览器链的漏接看门狗（fetchSegmentVia-
   * PassiveSniff 判漏接后）：以 skipSniff=true 转入，直入宿主 CDP →
   * 宿主 fetch 两级，且发生在链落页面级 WebView 各级之前（2026-12-10
   * 09:25 真机实证：主链同病——等不到旁听交付后落页面级链，用户停在
   * 日志页时整批 0/4 秒败收场；覆盖关系：看门狗补抓与页面级回落是同
   * 一落点的前后两段，补抓失败才续走页面级各级，原口径不变）。
   * r547：取地址口径——进链先问旁听的现行地址表：会话内清单刷新证实
   * 的现行地址优先于存量地址（存量可能已脱钩，2026-12-10 09:41 真机
   * 第 854 片存量地址 uTLS 404 / 宿主 CDP 403）；清单刷新未生效时，
   * 落选 200 留痕的候选现行地址在宿主两级里先试一轮，失败再回现行/
   * 存量地址按原口径走（顺序与结果都打日志）。宿主两级抽为
   * fetchViaHostLevels 供两轮共用，各级日志口径不变。
   */
  private async fetchParkedSegment(task: DownloadTaskInfo, seg: HlsSegment,
    onBytes?: (task: DownloadTaskInfo) => void,
    skipSniff: boolean = false): Promise<ArrayBuffer> {
    // r549：本轮内部错误标记先清零，一级旁听若死于本地文件类错误再置位
    this.parkedInternalRounds.delete(task.id);
    // r547：现行地址优先——旁听会话内清单刷新证实的地址覆盖存量地址。
    // seg 与任务分片表（playlistSegments）是同一批对象，改写后本任务
    // 后续各路（含新建旁听会话时拼的 infos）都用现行地址，不再拿已
    // 脱钩的存量地址反复撞 404/403。
    const liveUri: string = CdpPassiveSniffer.liveAddress(task.id, seg.index);
    if (liveUri.length > 0 && liveUri !== seg.uri) {
      logInfo(`挂起补片：分片 ${seg.index} 用清单刷新后的现行地址补抓（存量地址已脱钩）`);
      seg.uri = liveUri;
    }
    let lastError: Error | null = null;
    // 第一级：宿主旁听（会话机器自管宿主页载入与播放器定位）
    // r546：skipSniff（漏接看门狗转入）时跳过本级——该片已被看门狗判
    // 定为旁听捕获不到（清单登记地址与播放器请求对不上），再等一轮
    // 只是重演干等；直入宿主 CDP/fetch 两级定点补抓。
    // r606：CDP 连续超时降级期跳过旁听级直达宿主 fetch——旁听等待
    // 与 CDP 级在宿主繁忙时只会串行烧满 45s+12s（11:02:48 片 608
    // 实证 65s+ 后 fetch 秒回）
    if (!skipSniff && CdpPassiveSniffer.isCdpDegraded()) {
      logWarn(`挂起补片：分片 ${seg.index} CDP 降级期跳过旁听级，直达宿主 fetch`);
    } else if (!skipSniff && this.passiveSniffAllowed(task.id)) {
      const sniffStart: number = Date.now();
      try {
        const buf: ArrayBuffer = await this.fetchSegmentViaPassiveSniff(task, seg, onBytes);
        logInfo(`挂起补片：分片 ${seg.index} 经宿主旁听抄到（${buf.byteLength} 字节，本级用时 ${Date.now() - sniffStart}ms）`);
        return buf;
      } catch (e) {
        lastError = HttpClient.normalizeError(e as Object);
        // r549：一级死于内部文件类错误（标记与落盘脱钩）→ 本轮该片记
        // 内部错误，fillParkedOnce 不把它算真尝试、不烧尾段安全阀。
        if (HlsDownloader.isLocalFileError(lastError)) {
          this.parkedInternalRounds.add(task.id);
        }
        logWarn(`挂起补片：分片 ${seg.index} 宿主旁听失败（${lastError.message}，本级用时 ${Date.now() - sniffStart}ms），改试宿主 CDP`);
      }
    }
    // r549：一级旁听的会话扫掠可能刚把清单刷新落表（尾段补抓旧口径里
    // 一级先死、刷新从未发生）——进宿主两级前再解析一次现行地址，刷新
    // 已生效就换现行地址再战，不再拿已死的存量地址撞 403。
    const liveUriAfterSniff: string = CdpPassiveSniffer.liveAddress(task.id, seg.index);
    if (liveUriAfterSniff.length > 0 && liveUriAfterSniff !== seg.uri) {
      logInfo(`挂起补片：分片 ${seg.index} 一级后清单刷新已生效，改用现行地址走宿主两级（存量地址已脱钩）`);
      seg.uri = liveUriAfterSniff;
    }
    // CDP/fetch 两级的前置：宿主页须停在任务来源页。无会话时显式载入
    // （已在该页时 loadPage 内部走复用短路）；载入失败不拦，两级照试、
    // 各自按原口径报错。
    if (!CdpPassiveSniffer.hasActiveSession()) {
      const pageUrl: string = task.referer ?? '';
      if (pageUrl.length > 0 && SniffHost.hasController()) {
        const loaded: boolean = await SniffHost.loadPageEarly(pageUrl);
        if (!loaded) {
          logWarn('挂起补片：宿主来源页载入失败，仍继续试宿主 CDP/fetch 两级');
        }
      }
    }
    // r547：候选现行地址先试——清单刷新未生效时，旁听落选 200 留痕的
    // 候选是播放器本人刚用过且回 200 的地址，比存量地址可信；用它走
    // 一轮宿主两级，失败立即回现行/存量地址按原口径再走一轮（顺序与
    // 结果都打日志）。候选试抓成功时 seg.uri 留在候选地址（已实证
    // 可用），后续各路同享。
    const candidateUri: string = CdpPassiveSniffer.candidateAddress(task.id, seg.index);
    if (candidateUri.length > 0 && candidateUri !== seg.uri) {
      const fallbackUri: string = seg.uri;
      logInfo(`挂起补片：分片 ${seg.index} 先试候选现行地址（旁听落选 200 留痕）`);
      seg.uri = candidateUri;
      try {
        const buf: ArrayBuffer = await this.fetchViaHostLevels(task, seg, onBytes);
        logInfo(`挂起补片：分片 ${seg.index} 候选现行地址补抓成功`);
        return buf;
      } catch (e) {
        const candErr: Error = HttpClient.normalizeError(e as Object);
        logWarn(`挂起补片：分片 ${seg.index} 候选现行地址补抓失败（${candErr.message}），回现行/存量地址再试`);
        seg.uri = fallbackUri;
      }
    }
    try {
      return await this.fetchViaHostLevels(task, seg, onBytes);
    } catch (e) {
      lastError = HttpClient.normalizeError(e as Object);
    }
    throw lastError ?? new Error(`挂起分片补抓失败: ${redactUrlForLog(seg.uri)}`);
  }

  /**
   * r547：宿主 CDP → 宿主 fetch 两级（原 fetchParkedSegment 的后两级
   * 原样抽出）：候选现行地址试抓与现行/存量地址正抓共用同一实现，
   * 各级成败日志与抽出前逐字一致。全失败抛最后一级的错误。
   */
  private async fetchViaHostLevels(task: DownloadTaskInfo, seg: HlsSegment,
    onBytes?: (task: DownloadTaskInfo) => void): Promise<ArrayBuffer> {
    let lastError: Error | null = null;
    // 第二级：宿主 CDP（网络层读正文，CORS 拦不住）
    if (seg.byteRange.length === 0 && CdpFetcher.isHostAvailable() &&
      !CdpPassiveSniffer.isCdpDegraded()) {
      const cdpStart: number = Date.now();
      try {
        const buf: ArrayBuffer = await this.fetchSegmentViaCdpHost(task, seg, onBytes);
        logInfo(`挂起补片：分片 ${seg.index} 经宿主 CDP 取到（${buf.byteLength} 字节，本级用时 ${Date.now() - cdpStart}ms）`);
        return buf;
      } catch (e) {
        lastError = HttpClient.normalizeError(e as Object);
        logWarn(`挂起补片：分片 ${seg.index} 宿主 CDP 失败（${lastError.message}，本级用时 ${Date.now() - cdpStart}ms），改试宿主 fetch`);
      }
    }
    // 第三级：宿主 fetch
    try {
      const buf: ArrayBuffer = await this.fetchSegmentViaHostFetch(task, seg, onBytes);
      logInfo(`挂起补片：分片 ${seg.index} 经宿主 fetch 取到（${buf.byteLength} 字节）`);
      return buf;
    } catch (e) {
      lastError = HttpClient.normalizeError(e as Object);
      logWarn(`挂起补片：分片 ${seg.index} 宿主 fetch 也失败: ${lastError.message}`);
    }
    throw lastError ?? new Error(`挂起分片补抓失败: ${redactUrlForLog(seg.uri)}`);
  }

  /**
   * r513：浏览器上下文分片链：WebView 下载 → CDP → WebView fetch（与
   * fetchSegmentAfterAria2 里 WebView 优先路同一顺序），全失败才抛错。
   * browserOnlyTasks 里的任务整段走这条链，不再碰 Aria2 与原生。
   * r516：链首新增第一级「被动旁听抄分片」（零新请求），失败干净降级到
   * 原有各级；各级补耗时日志——旧版链内等待全程无声（90 秒量级逐级干等），
   * 真机只看到进度冻结，说不清卡在哪一级。
   * r534：链首旁听级加启动门——已打标任务须 uTLS 级已判死才许进旁听
   * （详见链内注释）；门本身与各级顺序均未动。
   */
  private async fetchSegmentViaBrowserChain(task: DownloadTaskInfo, seg: HlsSegment,
    onBytes?: (task: DownloadTaskInfo) => void): Promise<ArrayBuffer> {
    let lastError: Error | null = null;
    // r516 第一级：被动旁听（判死后整任务跳过，不逐片重试）
    // r518：旁听改走根层常驻宿主、不再依赖浏览器页，故排在 waitUntilReady
    // 之前——用户停在首页时浏览器页已销毁，等挂载只会白等 12 秒还轮不到旁听。
    // r534 旁听启动门：本链只服务已打标任务——uTLS 级未判死时落到本链的
    // 片是逐片回落（uTLS 已试过该片或整批已试），不许在此启动旁听会话，
    // 跳过旁听直接走下面需要浏览器页的各级；只有 uTLS 级已判死、流程
    // 确实整段回落到浏览器链时，旁听才按原口径启动（判死标记本进程内
    // 不撤销，旁听失败重试不会让 uTLS 复活成热循环）。
    // r539 扩一格：接管已判死的任务同样放行——直拉路线（含探针背书的
    // 接管）都已实测走不通，旁听就是它剩下的路，不许被旧门挡在门外。
    if (this.passiveSniffAllowed(task.id) &&
      (!this.browserOnlyTasks.has(task.id) || this.utlsDeadTasks.has(task.id) ||
        this.takeoverDeadTasks.has(task.id))) {
      const sniffStart: number = Date.now();
      try {
        const buf: ArrayBuffer = await this.fetchSegmentViaPassiveSniff(task, seg, onBytes);
        logInfo(`分片 ${seg.index} 经旁听抄到（${buf.byteLength} 字节，本级用时 ${Date.now() - sniffStart}ms）`);
        return buf;
      } catch (e) {
        lastError = HttpClient.normalizeError(e as Object);
        // r546：漏接看门狗判定的片——赶在页面级 WebView 各级之前，先
        // 转常驻宿主路径定点补抓（r544 宿主链跳旁听级）。补抓失败才
        // 按原口径续走下方页面级各级，行为不回归。
        if (lastError.message.indexOf(HlsDownloader.SEGMENT_MISSED_PREFIX) === 0) {
          const rescueStart: number = Date.now();
          try {
            const buf: ArrayBuffer = await this.fetchParkedSegment(task, seg, onBytes, true);
            logInfo(`分片 ${seg.index} 经漏接宿主补抓取到（${buf.byteLength} 字节，本级用时 ${Date.now() - rescueStart}ms）`);
            return buf;
          } catch (e2) {
            lastError = HttpClient.normalizeError(e2 as Object);
            logWarn(`分片 ${seg.index} 漏接宿主补抓失败（${lastError.message}，本级用时 ${Date.now() - rescueStart}ms），续走 WebView 下载各级`);
          }
        } else {
          logWarn(`分片旁听失败（${lastError.message}，本级用时 ${Date.now() - sniffStart}ms），改试 WebView 下载: ${redactUrlForLog(seg.uri)}`);
        }
      }
    }
    // r553：进链预检——后台/浏览器页没打开时下方各级注定全灭，直接
    // 抛同形不可用错误按挂起处理，不逐级空撞、也不白等挂载（判据与
    // 误判保护见 browserPageBlocker 注）。
    const chainBlocker: Error | null = this.browserPageBlocker();
    if (chainBlocker) {
      logInfo(`分片 ${seg.index} 浏览器兜底预检未过（${chainBlocker.message}），跳过浏览器页各级、直接按挂起处理`);
      throw chainBlocker;
    }
    // r515：从 WebView 下载起的各级都要浏览器页——先等 WebView 重新挂载
    // （回前台续传竞态）；等不到也照常往下走，由各通道按原口径报
    // WEBVIEW_UNAVAILABLE、任务照原口径暂停。
    await WebViewFetcher.waitUntilReady(HlsDownloader.WEBVIEW_REMOUNT_WAIT_MS);
    const dlStart: number = Date.now();
    try {
      const buf: ArrayBuffer = await this.fetchSegmentViaWebViewDownload(task, seg, onBytes);
      logInfo(`分片 ${seg.index} 经 WebView 下载取到（${buf.byteLength} 字节，本级用时 ${Date.now() - dlStart}ms）`);
      return buf;
    } catch (e) {
      lastError = HttpClient.normalizeError(e as Object);
      logWarn(`分片 WebView 下载失败（${lastError.message}，本级用时 ${Date.now() - dlStart}ms），改试 CDP: ${redactUrlForLog(seg.uri)}`);
    }
    if (CdpFetcher.isAvailable()) {
      try {
        return await this.fetchSegmentViaCdp(task, seg, this.headersFor(task, seg.uri), onBytes);
      } catch (e) {
        lastError = HttpClient.normalizeError(e as Object);
        logWarn(`分片 CDP 失败（${lastError.message}），改试 WebView fetch: ${redactUrlForLog(seg.uri)}`);
      }
    }
    try {
      return await this.fetchSegmentViaWebView(task, seg, this.headersFor(task, seg.uri), onBytes);
    } catch (e) {
      lastError = HttpClient.normalizeError(e as Object);
      logWarn(`分片 WebView fetch 也失败: ${redactUrlForLog(seg.uri)} - ${lastError.message}`);
    }
    throw lastError ?? new Error(`分片下载失败: ${redactUrlForLog(seg.uri)}`);
  }

  /** 拉取一个分片的二进制内容，带 3 次重试 */
  private async fetchSegment(task: DownloadTaskInfo, seg: HlsSegment,
    onBytes?: (task: DownloadTaskInfo) => void): Promise<ArrayBuffer> {
    // r539：host 标记任务（未经任务级标记）同样直走浏览器链——该 host
    // 已被实证只认浏览器门，Aria2 批量/原生兜底只是白撞一轮 403。
    //（已打标任务在上面先行返回，两条不冲突。）
    if (this.hostGateTasks.has(task.id)) {
      return await this.fetchSegmentViaBrowserChain(task, seg, onBytes);
    }
    // r513：整段切浏览器上下文的任务直走浏览器链，不再试 Aria2/原生
    // r534：已打标任务先走 uTLS 直拉（本级未判死时）——r533 前这里直奔
    // 浏览器链、链首就是旁听，打标所在批次的兜底片全卡在旁听里干等
    // （r532 真机 207 秒）。本级失败（已计数、可能就此判死）才落回
    // 浏览器链，链内旁听门按判死状态放行（见 fetchSegmentViaBrowserChain）。
    if (this.browserOnlyTasks.has(task.id)) {
      if (!this.utlsDeadTasks.has(task.id)) {
        try {
          return await this.fetchSegmentViaUtlsCounted(task, seg, onBytes);
        } catch (e) {
          logWarn(`分片 ${seg.index} uTLS 直拉失败（${(e as Error).message}），改走浏览器链: ${redactUrlForLog(seg.uri)}`);
        }
      }
      return await this.fetchSegmentViaBrowserChain(task, seg, onBytes);
    }
    // r579：已验证 uTLS 通道的普通任务直走 uTLS；失败摘标记落回既有链。
    if (this.utlsPreferredTasks.has(task.id)) {
      try {
        return await this.fetchSegmentViaUtls(task, seg, onBytes);
      } catch (e) {
        this.utlsPreferredTasks.delete(task.id);
        logWarn(`分片 ${seg.index} uTLS 直拉失败（${HttpClient.normalizeError(e as Object).message}），摘除 uTLS 通道标记、改走原有链路`);
      }
    }
    // r514：已验证会话头通道的任务直走该通道；失败（会话可能已失效）摘标记后
    // 落回下面的 Aria2 首试 + 既有兜底链。
    if (this.sessionNativeTasks.has(task.id)) {
      try {
        return await this.fetchSegmentViaSessionNative(task, seg, onBytes);
      } catch (e) {
        if (!HttpClient.isConnectionError(e as Error)) {
          this.sessionNativeTasks.delete(task.id);
        }
        logWarn(`分片 ${seg.index} 原生+会话头失败（${(e as Error).message}），${HttpClient.isConnectionError(e as Error) ? '连接层瞬时失败保留会话标记' : '摘除会话通道标记'}、改走原有链路`);
      }
    }
    const headers: Record<string, string> = this.headersFor(task, seg.uri);
    let lastError: Error | null = null;
    // r589：BYTERANGE 片默认原生精确 Range，跳过 Aria2 整文件 Range 试探
    // （aria2 对区间请求易 errorCode=8/416 且每批重复等超时）；原生失败
    // 落回既有兜底链（浏览器/uTLS 等），不回 Aria2。
    const rangeSpec: ByteRangeSpec | null = parseByteRangeSpec(seg.byteRange);
    if (seg.byteRange.length > 0 && rangeSpec === null) {
      throw new Error(`分片 BYTERANGE 非法: ${seg.byteRange}`);
    }
    if (rangeSpec !== null) {
      try {
        return await this.fetchSegmentNativeRange(task, seg, rangeSpec, onBytes);
      } catch (e) {
        lastError = HttpClient.normalizeError(e as Object);
        logWarn(`分片 ${seg.index} BYTERANGE 原生 Range 失败（${lastError.message}），改试兜底链`);
        return await this.fetchSegmentAfterAria2(task, seg, headers, lastError, onBytes);
      }
    }
    // r247：先试 Aria2（实测能过 CDN 的传输；失败就落回原有链路，不改下面任何逻辑）。
    try {
      return await this.fetchSegmentViaAria2(task, seg, headers, onBytes);
    } catch (e) {
      // r456：被暂停/取消摘除的 Aria2 分片立刻上抛——它不是失败，落进下面的
      // 兜底/重试链会把“立即暂停”拖成几十秒的重试，语义全错。
      if (HlsDownloader.isAria2Cancelled(e as Error) &&
        !this.netSwitchInterrupted(task.id)) {
        throw HttpClient.normalizeError(e as Object);
      }
      lastError = e as Error;
      if (HlsDownloader.isAria2Cancelled(e as Error)) {
        logInfo(`分片 ${seg.index} Aria2 被切网打断，改走兜底链在新网络重发`);
      } else {
        // r635：单片路此前不记 TLS 熔断，握手失败逐片重复陪等；与批量同口径
        this.noteAria2TlsFailure(seg.uri, lastError.message);
      }
      if (seg.byteRange.length > 0 && HlsDownloader.isAria2RangeIncompatible(lastError.message)) {
        this.tripByteRangeBreaker(task, lastError.message);
      }
      logWarn(`分片 Aria2 拉取失败，改试原有链路: ${(e as Error).message}`);
    }
    return await this.fetchSegmentAfterAria2(task, seg, headers, lastError, onBytes);
  }

  /**
   * r463 拆分：fetchSegment 在 Aria2 首试失败后的全部兜底链（WebView 优先路 →
   * 原生 3 次重试 → WebView/CDP 兜底），逻辑与拆分前逐字一致，只是入口改成
   * 由 fetchSegment 与批量路径共同调用。aria2Error 是 Aria2 首试（单片或批量）
   * 的错误，进来时作 lastError 初值，后续分支对它的读写与拆分前完全相同。
   * 批量路径跳过 Aria2 首试是刻意的：批量里已经试过一轮，再单下一遍纯浪费
   * （超时类失败还会把整批拖住几十秒）。
   */
  private async fetchSegmentAfterAria2(task: DownloadTaskInfo, seg: HlsSegment,
    headers: Record<string, string>, aria2Error: Error | null,
    onBytes?: (task: DownloadTaskInfo) => void): Promise<ArrayBuffer> {
    let lastError: Error | null = aria2Error;
    // 这条任务之前走过 WebView 兜底：默认后续分片直接走 WebView，不再浪费时间原生重试。
    // r229：先试 WebView“下载”（不走 CORS，.ts 能过），再试 WebView fetch（CORS 会拦 .ts）。
    // 但 WebView 也会失败（站点按 IP 限速/风控时，浏览器上下文一样 403）——以前这里直接 return，
    // 失败连日志都没有，只剩外层一句“HLS 下载失败: HTTP 403”。现在记日志并退回原生再试。
    // r517：browserOnly 任务不走这条 WebView 优先路——它排在旁听级之前，
    // 若不排除，browserOnly 任务的分片会先逐片 WebView 下载、永远轮不到旁听
    // （r516 真机旁听零启动的根因之一，详见下方尾部旁听级注释）。整段跳过，
    // 落到下方打标检查之后的尾部旁听级。
    if (this.webViewPreferredTasks.has(task.id) && !this.browserOnlyTasks.has(task.id)) {
      // r553：进链预检——注定不可用时整段跳过（不逐级空撞），直接落
      // 下方原生+会话头/原生重试（网络路径不依赖浏览器页，后台照常
      // 可用）；预检口径见 browserPageBlocker 注。
      const prefBlocker: Error | null = this.browserPageBlocker();
      if (prefBlocker) {
        logInfo(`分片 ${seg.index} WebView 优先路预检未过（${prefBlocker.message}），跳过浏览器页各级、续走原生`);
      } else {
        // r515：先等 WebView 重新挂载（回前台续传竞态）。
        await WebViewFetcher.waitUntilReady(HlsDownloader.WEBVIEW_REMOUNT_WAIT_MS);
        try {
          return await this.fetchSegmentViaWebViewDownload(task, seg, onBytes);
        } catch (e) {
          logWarn(`分片 WebView 下载失败（${(e as Error).message}），改试 CDP: ${redactUrlForLog(seg.uri)}`);
        }
        // r239：CDP（页面 fetch 是子资源请求，getResponseBody 在网络层读正文，CORS 拦不住）。
        if (CdpFetcher.isAvailable()) {
          try {
            return await this.fetchSegmentViaCdp(task, seg, headers, onBytes);
          } catch (e) {
            logWarn(`分片 CDP 失败（${(e as Error).message}），改试 WebView fetch: ${redactUrlForLog(seg.uri)}`);
          }
        }
        try {
          return await this.fetchSegmentViaWebView(task, seg, headers, onBytes);
        } catch (e) {
          lastError = e as Error;
          logWarn(`分片 WebView 拉取失败（${lastError.message}），改回原生再试: ${redactUrlForLog(seg.uri)}`);
          this.webViewPreferredTasks.delete(task.id);
        }
      }
    }
    // r514：Aria2 已失败、WebView 优先路不适用或已失败时，先试一级
    // 「原生+会话头」（实时会话 Cookie + 浏览器 UA）。取到就给任务打标，
    // 后续分片由 fetchSegment/fetchBatchSettled 直走该通道（跳过 Aria2）；
    // 失败只记日志，继续下面既有的原生重试与浏览器兜底（r513 口径不变）。
    if (!this.sessionNativeTasks.has(task.id)) {
      try {
        const session: SessionHeaderSet = this.sessionHeadersFor(task, seg.uri);
        logInfo(`分片 ${seg.index} 改走原生+会话头（已附加会话头：Cookie ${session.cookieCount} 条）`);
        const buf: ArrayBuffer = await this.fetchSegmentViaSessionNative(task, seg, onBytes);
        this.sessionNativeTasks.add(task.id);
        logInfo(`分片 ${seg.index} 经原生+会话头取到：任务 ${task.id} 后续分片直走会话头原生通道`);
        return buf;
      } catch (e) {
        logWarn(`分片 ${seg.index} 原生+会话头失败: ${(e as Error).message}`);
      }
    }
    for (let attempt = 0; attempt < MAX_RETRY; attempt++) {
      let lastReceived = 0;
      try {
        // r186 M-32：带 BYTERANGE 的分片只拉该字节区间（多个分片常共用同一个文件地址）
        let buf: ArrayBuffer;
        if (seg.byteRange.length > 0) {
          const parts: string[] = seg.byteRange.split('@');
          const len: number = parseInt(parts[0], 10);
          const off: number = parts.length > 1 ? parseInt(parts[1], 10) : 0;
          if (isNaN(len) || isNaN(off) || len <= 0 || off < 0) {
            throw new Error(`分片 BYTERANGE 非法: ${seg.byteRange}`);
          }
          buf = await HlsDownloader.fetchRangeExact(seg.uri, off, off + len - 1, headers);
          task.downloadedSize += buf.byteLength;
          if (onBytes) {
            onBytes(task);
          }
        } else {
          buf = await HttpClient.fetchArrayBufferWithProgress(seg.uri, headers,
            (received: number) => {
              const delta: number = received - lastReceived;
              lastReceived = received;
              if (delta > 0) {
                task.downloadedSize += delta;
                if (onBytes) {
                  onBytes(task);
                }
              }
            });
          if (buf.byteLength > lastReceived) {
            task.downloadedSize += buf.byteLength - lastReceived;
            if (onBytes) {
              onBytes(task);
            }
          }
        }
        await SpeedLimiter.getInstance().throttle(task.id, task.url, buf.byteLength);
        this.noteSegBodySource(task, seg.index, '原生');
        return buf;
      } catch (e) {
        // 这次失败前已收到的字节已经算进已下载里，扣掉再重试，否则重试会重复计、进度超过 100%
        task.downloadedSize = Math.max(0, task.downloadedSize - lastReceived);
        lastError = e as Error;
        if (HlsDownloader.is403(lastError)) {
          // 403 有两种成因：CDN 按指纹拦原生（走 WebView 能过），或者请求太密被限速/风控（等一会儿才行）。
          // 页面还活着 → 立刻改走 WebView；页面已经关了（WebView 兜底不可用）→ 只能退避重试。
          if (WebViewFetcher.hasWebController()) {
            break;
          }
          // r535：立即打标——Aria2（aria2Error）与原生（本次）已双 403、
          // 且证据门过（条件与循环后打标块逐字一致）时，不等退避睡满
          // 30+60+90 秒：当场打标（落盘）并跳出循环，下方尾巴按 r534
          // 顺序先走 uTLS。同批并发的兄弟分片见任务已打标也直接跳出，
          // 不再各自磨一轮退避（2026-12-09 22:07 真机：重启续传先白等
          // 3 分钟才打标）。证据门不过（可能只是限速/风控）才走下面
          // 原有的慢速退避——退避自此只服务未打标任务与门不过的情形。
          if (this.browserOnlyTasks.has(task.id)) {
            break;
          }
          if (aria2Error && HlsDownloader.is403(aria2Error) &&
            (task.playlistText.length > 0 || this.browserContextPlaylistTasks.has(task.id))) {
            // r555：打标被「普通路线已出活」否决时不跳出——按未打标
            // 原路落到下方慢速退避（否决行已在打标入口打出）
            if (this.markBrowserOnlyTask(task)) {
              logWarn(`分片 Aria2 与原生均被 403：任务 ${task.id} 立即打标（不等退避），剩余分片整段改走浏览器上下文`);
              break;
            }
          }
          this.slowTasks.add(task.id);
          if (!this.rateLimitLogged.has(task.id)) {
            this.rateLimitLogged.add(task.id);
            logWarn(`分片 403 且浏览器页已关闭，无法走 WebView 兜底；改为慢速模式（并发 1）+ 退避重试`);
          }
          // 站点限速/风控要冷却：30s、60s、90s（共 3 分钟）通常比“立刻重试”有用得多
          const waitSec: number = 30 * (attempt + 1);
          logWarn(`分片 403，等 ${waitSec}s 后重试（第 ${attempt + 1}/${MAX_RETRY} 次）`);
          await HlsDownloader.sleep(waitSec * 1000);
          continue;
        }
        // 连接层失败（超时 / 连不上）且浏览器页还在：CDN 按指纹把原生连接挂住了，原生重试多少次都没用，
        // 立刻改走 WebView（和 403 一样跳出循环走下面的兜底），别浪费 3 次重试。
        if (HttpClient.isConnectionError(lastError) && WebViewFetcher.hasWebController()) {
          break;
        }
        // r579：TLS 握手类失败同路线重试无意义（指纹/协议被拒），
        // 不等浏览器页在场也直接跳出走尾巴（uTLS/浏览器各级降级）。
        if (HttpClient.isTlsError(lastError)) {
          logWarn(`分片 ${seg.index} 原生 TLS 握手失败，不重试同路线、直接降级兜底: ${lastError.message}`);
          break;
        }
        logWarn(`分片下载失败（第 ${attempt + 1} 次）: ${redactUrlForLog(seg.uri)} - ${(e as Error).message}`);
        // r618：连接层（VPN 抖动）退避拉长 2/4/8s，给隧道恢复窗口；
        // 非连接类维持 1/2/3s。
        await HlsDownloader.sleep(HttpClient.isConnectionError(lastError) ?
          2000 * Math.pow(2, attempt) : 1000 * (attempt + 1));
      }
    }
    // r513：带嗅探正文的任务，本片在 Aria2（aria2Error）与原生（lastError）
    // 两条通道都吃 403——该 CDN 只认浏览器会话已成定局：打上 browserOnly
    // 标记，剩余分片整段切浏览器上下文（本片仍走下面的兜底链完成）。
    // r523：打标的证据门补一条——本轮清单是经浏览器上下文链才取回的
    // （browserContextPlaylistTasks 有账）：原生各级拉清单先全灭、只有
    // 浏览器上下文能取回，与「带嗅探正文」同等证明该 CDN 只认浏览器
    // 会话。r522 真机定性：旧门只有 playlistText 一条，没带嗅探正文、
    // start 时现拉清单的任务恒过不了门——打标永不发生，下方旁听级被
    // browserOnly 门挡在外面且全程无一行日志，分片双 403 后整链掉进
    // 旧尾巴、旁听零调用。门不过时也必须出声（每任务只记一次）：写明
    // 被哪道门挡住，跳过不许再静默。
    if (aria2Error && HlsDownloader.is403(aria2Error) &&
      lastError && HlsDownloader.is403(lastError) && !this.browserOnlyTasks.has(task.id)) {
      if (task.playlistText.length > 0 || this.browserContextPlaylistTasks.has(task.id)) {
        // r535：走统一打标入口（内存 + 落盘同写）；r535 起多数任务已在
        // 重试循环内立即打标、到不了这里，本块保留给页面在场（循环首
        // 次 403 即 break）等未在循环内打标的路径。
        // r555：被「普通路线已出活」否决时不打本行（否决行已在打标
        // 入口打出），本片照旧走下方兜底尾巴。
        if (this.markBrowserOnlyTask(task)) {
          logWarn(`分片 Aria2 与原生均被 403：任务 ${task.id} 剩余分片整段改走浏览器上下文`);
        }
      } else if (!this.browserOnlyMarkDeniedLogged.has(task.id)) {
        this.browserOnlyMarkDeniedLogged.add(task.id);
        logWarn(`分片 Aria2 与原生均被 403，但任务 ${task.id} 未打 browserOnly 标记：无嗅探清单正文、本轮清单亦非浏览器上下文取回（打标证据门未过）——本片继续走下方浏览器兜底各级，后续分片不直走旁听`);
      }
    }
    // 原生失败且是 403 或连接层失败：改走浏览器上下文各级兜底
    // r229：先试 WebView“下载”（不走 CORS，.ts 能过），再试 WebView fetch（CORS 会拦 .ts）
    // r579：Aria2 TLS 握手失败也进尾巴（哪怕原生 lastError 形态未归类）——
    // 握手被拒是换指纹路线的信号，不许在尾巴门外整片判死。
    if (lastError && (HlsDownloader.is403(lastError) || HttpClient.isConnectionError(lastError) ||
      (aria2Error !== null && HttpClient.isTlsError(aria2Error)))) {
      // r579：普通任务（未打标）先试一级 uTLS 直拉（Chrome 指纹）——
      // Aria2/原生 TLS 握手被 CDN 拒时这是最对症的兜底，且不依赖
      // 浏览器页、后台可用。成功打 utlsPreferred 标记，后续直走；
      // 失败记日志续走下方浏览器各级。BYTERANGE 片本级无 Range 手段跳过。
      if (!this.browserOnlyTasks.has(task.id) && seg.byteRange.length === 0 &&
        !this.utlsDeadTasks.has(task.id)) {
        try {
          const buf: ArrayBuffer = await this.fetchSegmentViaUtls(task, seg, onBytes);
          this.utlsPreferredTasks.add(task.id);
          logInfo(`分片 ${seg.index} 经 uTLS 直拉取到（${buf.byteLength} 字节）：任务 ${task.id} 后续分片直走 uTLS 通道`);
          return buf;
        } catch (e) {
          logWarn(`分片 ${seg.index} uTLS 直拉失败（${HttpClient.normalizeError(e as Object).message}），改试浏览器兜底各级: ${redactUrlForLog(seg.uri)}`);
        }
      }
      // r517：browserOnly 任务先走旁听级——这是 r516 旁听真机零启动的根因处：
      // r516 只把旁听接在 fetchSegmentViaBrowserChain 首级，而任务打上
      // browserOnly 标记的那一批走的是本函数（fetchSegmentAfterAria2）的兜底
      // 尾巴，本片与同批其余片都从这里直奔 WebView 下载；要等本批全部结算、
      // 下一批进 fetchBatchSettled 才轮得到那条链——12:08 真机一轮里第一批
      // 在尾巴里耗尽日志窗口都没结算完，旁听从未被进入。在打标点同一调用的
      // 尾部先试旁听（会话启动/判死口径与链内 fetchSegmentViaPassiveSniff
      // 完全一致），才满足「旁听先于任何逐片 WebView 下载」。
      // r518：旁听改走根层常驻宿主后，用户停在首页（浏览器页已销毁、
      // hasWebController 为 false）时也必须能进这一级——旁听级自此提出
      // hasWebController 门外；门内仍是需要浏览器页的 WebView 下载/CDP/fetch，
      // 口径与 r517 前逐字一致。
      // r534：尾巴顺序重排——已打标任务先走 uTLS 直拉（打标刚在本函数
      // 上方发生的那批正是 r532 真机卡 207 秒的现场：标记打完，同批兜底
      // 片直奔旁听整批干等）。本级未判死时先试本级（与批量池共用计数/
      // 判死），失败才往下走；旁听级加判死门：只有本级已判死才许启动
      // 会话，未判死时跳过旁听、直接走下方 hasWebController 门内的
      // WebView 下载/CDP/fetch（口径与链内启动门一致，防环同理：判死
      // 标记本进程内不撤销）。
      if (this.browserOnlyTasks.has(task.id) && !this.utlsDeadTasks.has(task.id)) {
        try {
          const buf: ArrayBuffer = await this.fetchSegmentViaUtlsCounted(task, seg, onBytes);
          logInfo(`分片 ${seg.index} 经 uTLS 直拉取到（${buf.byteLength} 字节）`);
          return buf;
        } catch (e) {
          logWarn(`分片 ${seg.index} uTLS 直拉失败（${(e as Error).message}），改试浏览器兜底各级: ${redactUrlForLog(seg.uri)}`);
        }
      }
      if (this.browserOnlyTasks.has(task.id) &&
        (this.utlsDeadTasks.has(task.id) || this.takeoverDeadTasks.has(task.id)) &&
        this.passiveSniffAllowed(task.id)) {
        const sniffStart: number = Date.now();
        try {
          const buf: ArrayBuffer = await this.fetchSegmentViaPassiveSniff(task, seg, onBytes);
          logInfo(`分片 ${seg.index} 经旁听抄到（${buf.byteLength} 字节，本级用时 ${Date.now() - sniffStart}ms）`);
          return buf;
        } catch (e) {
          const sniffErr: Error = HttpClient.normalizeError(e as Object);
          // r546：漏接片同链内口径——先转常驻宿主路径定点补抓，失败
          // 才续走下方浏览器兜底各级（覆盖关系与链内一致）
          if (sniffErr.message.indexOf(HlsDownloader.SEGMENT_MISSED_PREFIX) === 0) {
            try {
              const buf: ArrayBuffer = await this.fetchParkedSegment(task, seg, onBytes, true);
              logInfo(`分片 ${seg.index} 经漏接宿主补抓取到（${buf.byteLength} 字节）`);
              return buf;
            } catch (e2) {
              logWarn(`分片 ${seg.index} 漏接宿主补抓失败（${(e2 as Error).message}），续走浏览器兜底各级: ${redactUrlForLog(seg.uri)}`);
            }
          } else {
            logWarn(`分片旁听失败（${sniffErr.message}，本级用时 ${Date.now() - sniffStart}ms），改试浏览器兜底各级: ${redactUrlForLog(seg.uri)}`);
          }
        }
      }
      // r553：尾巴预检——控制器对象在、但应用在后台（组件已分离）或
      // 浏览器页不在导航栈时，各级仍是注定全灭：跳过不撞，抛错口径
      // 不变（仍抛原生侧的 lastError，与控制器不在时同路）；预检判据
      // 见 browserPageBlocker 注。
      const tailBlocker: Error | null = this.browserPageBlocker();
      if (tailBlocker) {
        logInfo(`分片 ${seg.index} 浏览器兜底尾巴预检未过（${tailBlocker.message}），跳过浏览器页各级`);
        // r708：消除首轮「假失败」——browserOnly/hostGate 任务的普通路线
        //（Aria2/原生/uTLS）在浏览器门 CDN 上注定 403，唯一活路是浏览器链；
        // 此刻浏览器页各级被整体跳过、旁听会话可能还在热身、探针结论尚未
        // 落账，兜底链于是带着原生 403 抛出。这处 403 是「没有走成浏览器
        // 链」的假象，不是路线判死：若原样抛出，首批判在探针 P7=200 落账
        // 之前判死整个任务，只能等 71 秒自动重试命中标记才成功（2026-12-13
        // 15:38:54 实证）。改：已打标任务且 lastError 非 park 类时，把它换成
        // 挂起信号（park 类），convertParkedErrors 据此转挂起待补，任务继续
        // 跑、探针/接管起来后由补片链补回，不再误报失败。普通任务与真实
        // 门控判死（401/403 且浏览器链在场并实答）口径一概不变。
        if ((this.browserOnlyTasks.has(task.id) || this.hostGateTasks.has(task.id)) &&
          lastError && !HlsDownloader.isParkClassError(lastError)) {
          lastError = tailBlocker;
        }
      }
      if (WebViewFetcher.hasWebController() && !tailBlocker) {
        // r515：先等 WebView 重新挂载（回前台续传竞态）。
        await WebViewFetcher.waitUntilReady(HlsDownloader.WEBVIEW_REMOUNT_WAIT_MS);
        try {
          logWarn(`分片原生拉取失败（${lastError.message}），改走 WebView 下载: ${redactUrlForLog(seg.uri)}`);
          const buf: ArrayBuffer = await this.fetchSegmentViaWebViewDownload(task, seg, onBytes);
          this.webViewPreferredTasks.add(task.id);
          return buf;
        } catch (e) {
          lastError = e as Error;
          logWarn(`分片 WebView 下载也失败，改试 CDP: ${redactUrlForLog(seg.uri)} - ${lastError.message}`);
        }
        // r239：CDP（页面 fetch 是子资源请求，getResponseBody 在网络层读正文，CORS 拦不住）。
        if (CdpFetcher.isAvailable()) {
          try {
            logWarn(`分片改走 CDP: ${redactUrlForLog(seg.uri)}`);
            const buf: ArrayBuffer = await this.fetchSegmentViaCdp(task, seg, headers, onBytes);
            this.webViewPreferredTasks.add(task.id);
            return buf;
          } catch (e) {
            lastError = e as Error;
            logWarn(`分片 CDP 也失败，改试 WebView fetch: ${redactUrlForLog(seg.uri)} - ${lastError.message}`);
          }
        }
        try {
          logWarn(`分片改走 WebView fetch: ${redactUrlForLog(seg.uri)}`);
          const buf: ArrayBuffer = await this.fetchSegmentViaWebView(task, seg, headers, onBytes);
          this.webViewPreferredTasks.add(task.id);
          return buf;
        } catch (e) {
          lastError = e as Error;
          logWarn(`分片 WebView 兜底也失败: ${redactUrlForLog(seg.uri)} - ${lastError.message}`);
        }
      }
    }
    if (lastError) {
      // r708：park 类错误（上面兜底尾巴整体跳过时换上的挂起信号）必须
      // 原样抛出——convertParkedErrors 只认 message 前缀，一旦包装成
      // 「分片 N 各路线均失败: …」前缀就被破坏、认不出、误判成任务失败。
      // 原样抛出的挂起信号会被转进挂起集待补，任务继续跑（探针/接管
      // 起来后补回），消除首轮假失败。非 park 类维持原包装口径不变。
      if (HlsDownloader.isParkClassError(lastError)) {
        throw lastError;
      }
      // r579：终局错误拼已试路线清单（r558 归因口径）：Aria2 错误在手
      // 且与 lastError 不同源时一并带上，不再只剩一句 Internal error。
      if (aria2Error && aria2Error.message !== lastError.message) {
        throw new Error(`分片 ${seg.index} 各路线均失败: Aria2[${aria2Error.message}] 原生/兜底[${lastError.message}]`);
      }
      throw lastError;
    }
    throw new Error(`分片下载失败: ${redactUrlForLog(seg.uri)}`);
  }

  /** AES-128/AES-256-CBC 解密单个分片（密钥长度定算法：16 字节 = AES-128，32 字节 = AES-256） */
  /** r189 M-31：SAMPLE-AES 分流：分片以 0x47 开头就是 TS（188 字节包），否则按 fMP4 解。
   * TS 分片一定以同步字节 0x47 开头；fMP4 媒体分片以 moof 盒子开头（尺寸首字节为 0x00），不会是 0x47。 */
  private async decryptSampleAes(data: Uint8Array, seg: HlsSegment, task: DownloadTaskInfo): Promise<Uint8Array> {
    if (data.byteLength > 0 && data[0] === 0x47) {
      return this.decryptSampleAesTsSegment(data, seg, task);
    }
    return this.decryptSampleAesSegment(data, seg, task);
  }

  /** r751：统一取 SAMPLE-AES 密钥（结果缓存 + 在途 Promise 复用，
   * 同一 keyUri 并发只拉一次，防临时文件互踩）。 */
  private async getSampleAesKey(seg: HlsSegment, task: DownloadTaskInfo): Promise<Uint8Array> {
    const cached: Uint8Array | undefined = this.keyCache.get(seg.keyUri);
    if (cached) {
      return cached;
    }
    let inFlight: Promise<Uint8Array> | undefined = this.keyInFlight.get(seg.keyUri);
    if (!inFlight) {
      const keyUri: string = seg.keyUri;
      inFlight = (async (): Promise<Uint8Array> => {
        const headers: Record<string, string> = this.headersFor(task, keyUri);
        const keyBuffer: ArrayBuffer = await this.fetchKeyBuffer(keyUri, headers, task);
        const key: Uint8Array = new Uint8Array(keyBuffer);
        if (key.byteLength !== 16) {
          throw new Error(`SAMPLE-AES 密钥长度异常: ${key.byteLength} 字节，应为 16 字节`);
        }
        this.keyCache.set(keyUri, key);
        return key;
      })();
      this.keyInFlight.set(seg.keyUri, inFlight);
      inFlight.then((_k: Uint8Array): void => {
        this.keyInFlight.delete(keyUri);
      }, (_e: Object): void => {
        this.keyInFlight.delete(keyUri);
      });
    }
    return await inFlight;
  }

  private async decryptSampleAesTsSegment(data: Uint8Array, seg: HlsSegment, task: DownloadTaskInfo): Promise<Uint8Array> {
    if (seg.keyMethod !== 'SAMPLE-AES-CTR') {
      return this.decryptTsPesStandardCbc(data, seg, task);
    }
    const key: Uint8Array = await this.getSampleAesKey(seg, task);
    const ivHex: string = seg.keyIv.length > 0 ? seg.keyIv : '00000000000000000000000000000000';
    const baseIv: Uint8Array = HlsDownloader.hexToBytes(ivHex);
    const pesPackets: TsPesPacket[] = HlsDownloader.parseTsPesPackets(data);
    if (pesPackets.length === 0) {
      throw new Error('SAMPLE-AES TS 分片里找不到 PES 包，无法按样本解密');
    }
    const out: Uint8Array = new Uint8Array(data);
    for (const pes of pesPackets) {
      let totalLen: number = 0;
      for (const s of pes.spans) {
        totalLen += s.len;
      }
      if (totalLen === 0) {
        continue;
      }
      const encBuf: Uint8Array = new Uint8Array(totalLen);
      let p: number = 0;
      for (const s of pes.spans) {
        encBuf.set(data.subarray(s.off, s.off + s.len), p);
        p += s.len;
      }
      const iv: Uint8Array = HlsDownloader.addIvCounter(baseIv, pes.index);
      const dec: Uint8Array = await this.decryptCtr(key, iv, encBuf);
      let q: number = 0;
      for (const s of pes.spans) {
        out.set(dec.subarray(q, q + s.len), s.off);
        q += s.len;
      }
    }
    return out;
  }

  /** r751：pattern 加密的块偏移（相对样本/PES 载荷起点）：cryptBlocks
   * 个加密块、skipBlocks 个明文块循环；pattern 未知/为 0 时整段按块。 */
  private static patternBlockOffsets(start: number, length: number,
    cryptBlocks: number, skipBlocks: number): number[] {
    const offsets: number[] = [];
    const end: number = start + length;
    if (cryptBlocks <= 0 || skipBlocks <= 0) {
      for (let off: number = start; off + 16 <= end; off += 16) {
        offsets.push(off);
      }
      return offsets;
    }
    const cycle: number = (cryptBlocks + skipBlocks) * 16;
    for (let base: number = start; base < end; base += cycle) {
      for (let b: number = 0; b < cryptBlocks; b++) {
        const off: number = base + b * 16;
        if (off + 16 <= end) {
          offsets.push(off);
        }
      }
    }
    return offsets;
  }

  /** r751：把解密后的块散射回 PES spans（虚拟载荷偏移 → 物理偏移）。 */
  private static scatterPesBlocks(out: Uint8Array, pes: TsPesPacket,
    plain: Uint8Array, offsets: number[]): void {
    if (plain.byteLength !== offsets.length * 16) {
      throw new Error(`TS SAMPLE-AES 解密长度异常：PID=${pes.pid}，PES=${pes.index}，明文长度=${plain.byteLength}，偏移数量=${offsets.length}`);
    }
    for (let i: number = 0; i < offsets.length; i++) {
      let virtual: number = offsets[i];
      let placed: boolean = false;
      for (const span of pes.spans) {
        if (virtual < span.len) {
          if (virtual + 16 > span.len) {
            // 块跨 span：逐字节散射
            let src: number = i * 16;
            let remain: number = 16;
            let v: number = virtual;
            for (const sp of pes.spans) {
              if (remain <= 0) {
                break;
              }
              if (v >= sp.len) {
                v -= sp.len;
                continue;
              }
              const take: number = Math.min(remain, sp.len - v);
              out.set(plain.subarray(src, src + take), sp.off + v);
              src += take;
              remain -= take;
              v = 0;
            }
            placed = remain === 0;
          } else {
            out.set(plain.subarray(i * 16, i * 16 + 16), span.off + virtual);
            placed = true;
          }
          break;
        }
        virtual -= span.len;
      }
      if (!placed) {
        throw new Error(`TS SAMPLE-AES 写回偏移异常：PID=${pes.pid}，PES=${pes.index}，偏移=${offsets[i]}`);
      }
    }
  }

  /** r751：TS SAMPLE-AES 标准选择性 CBC：音频 ADTS 帧内首块、
   * 视频/其它 PES 载荷自 32 字节后每 160 字节一块，IV=分片 IV+PES 序号。 */
  private async decryptTsPesStandardCbc(data: Uint8Array, seg: HlsSegment,
    task: DownloadTaskInfo): Promise<Uint8Array> {
    const key: Uint8Array = await this.getSampleAesKey(seg, task);
    const ivHex: string = seg.keyIv.length > 0 ? seg.keyIv : '00000000000000000000000000000000';
    const baseIv: Uint8Array = HlsDownloader.hexToBytes(ivHex);
    const pesPackets: TsPesPacket[] = HlsDownloader.parseTsPesPackets(data);
    if (pesPackets.length === 0) {
      throw new Error('SAMPLE-AES TS 分片里找不到 PES 包，无法按样本解密');
    }
    const out: Uint8Array = new Uint8Array(data);
    for (const pes of pesPackets) {
      let totalLen: number = 0;
      for (const s of pes.spans) {
        totalLen += s.len;
      }
      if (totalLen === 0) {
        continue;
      }
      const payload: Uint8Array = new Uint8Array(totalLen);
      let p: number = 0;
      for (const s of pes.spans) {
        payload.set(data.subarray(s.off, s.off + s.len), p);
        p += s.len;
      }
      const offsets: number[] = [];
      const isAudio: boolean = pes.streamId >= 0xc0 && pes.streamId <= 0xdf;
      if (isAudio && totalLen >= 7 && payload[0] === 0xff && (payload[1] & 0xf6) === 0xf0) {
        let frameOff: number = 0;
        let frames: number = 0;
        while (frameOff + 7 <= totalLen) {
          if (payload[frameOff] !== 0xff || (payload[frameOff + 1] & 0xf6) !== 0xf0) {
            break;
          }
          const frameLen: number = ((payload[frameOff + 3] & 0x03) << 11) |
            (payload[frameOff + 4] << 3) | ((payload[frameOff + 5] >> 5) & 0x07);
          const headerLen: number = (payload[frameOff + 1] & 0x01) === 0 ? 9 : 7;
          if (frameLen < headerLen || frameOff + frameLen > totalLen) {
            let firstNonZero: number = -1;
            for (let i: number = frameOff; i < totalLen; i++) {
              if (payload[i] !== 0) {
                firstNonZero = i;
                break;
              }
            }
            throw new Error(`TS SAMPLE-AES ADTS 帧截断、帧头异常或同步字错误：PID=${pes.pid}，PES=${pes.index}，已解析帧数=${frames}，异常帧起始偏移=${frameOff}，剩余字节=${totalLen - frameOff}，首个非零偏移=${firstNonZero}`);
          }
          if (frameOff + 16 + 16 <= frameOff + frameLen) {
            offsets.push(frameOff + 16);
          }
          frameOff += frameLen;
          frames++;
        }
      } else {
        for (let off: number = 32; off + 16 <= totalLen; off += 160) {
          offsets.push(off);
        }
      }
      if (offsets.length === 0) {
        continue;
      }
      const encBuf: Uint8Array = new Uint8Array(offsets.length * 16);
      for (let i: number = 0; i < offsets.length; i++) {
        encBuf.set(payload.subarray(offsets[i], offsets[i] + 16), i * 16);
      }
      const iv: Uint8Array = HlsDownloader.addIvCounter(baseIv, pes.index);
      const plain: Uint8Array = await this.decryptCbc(key, iv, encBuf);
      HlsDownloader.scatterPesBlocks(out, pes, plain, offsets);
    }
    return out;
  }

  /** r751：AES-128-CBC 无填充解密（SAMPLE-AES 块级）。 */
  private async decryptCbc(key: Uint8Array, iv: Uint8Array, data: Uint8Array): Promise<Uint8Array> {
    const keyGen = cryptoFramework.createSymKeyGenerator('AES128');
    const symKey = await keyGen.convertKey({ data: key } as cryptoFramework.DataBlob);
    const cipher = cryptoFramework.createCipher('AES128|CBC|NoPadding');
    const ivParams: cryptoFramework.IvParamsSpec = { algName: 'IvParamsSpec', iv: { data: iv } };
    await cipher.init(cryptoFramework.CryptoMode.DECRYPT_MODE, symKey, ivParams);
    const out = await cipher.doFinal({ data } as cryptoFramework.DataBlob);
    return new Uint8Array(out.data);
  }

  /** r190 M-31：把字节数组前 n 字节转成十六进制串（诊断用，同步失败时打进日志看分片到底是什么） */
  private static hexHead(data: Uint8Array, n: number): string {
    const count: number = Math.min(n, data.byteLength);
    let s: string = '';
    for (let i: number = 0; i < count; i++) {
      const h: string = data[i].toString(16).padStart(2, '0');
      s += h;
    }
    return s;
  }

  /** r189 M-31：解析 TS 分片，找出各 PID 的 PES 包及其加密载荷 spans。
   * r190：包长自适应——先试 188 / 192 / 204，取前 5 个包都对上同步字节的那个；都对不上就报错并带前 32 字节
   * 十六进制（Mux 流在手机上 188 对不上，可能是别的包长，也可能是数据本身被转码损坏，看日志里的 hex 才能定）。
   * 188 字节一包，同步字节必须是 0x47；adaptation field 跳过；PUSI=1 且载荷以 00 00 01 + 音视频
   * stream_id 开头的是新 PES 包（PES 头 9 + header_data_length 字节明文，之后才是加密载荷）；
   * PUSI=0 的包是当前 PES 包的延续，整段载荷都算加密部分。PAT/PMT 不含 PES 起始码，不会被追踪。 */
  private static parseTsPesPackets(data: Uint8Array): TsPesPacket[] {
    const pesPackets: TsPesPacket[] = [];
    const openPes: Map<number, PesState> = new Map<number, PesState>();
    const pesIndexByPid: Map<number, number> = new Map<number, number>();
    let physLen: number = 188;
    let coreOff: number = 0;
    let detected: boolean = false;
    const candidates: number[] = [188, 192, 204];
    for (const cand of candidates) {
      const core: number = cand === 192 ? 4 : 0;
      let ok: boolean = true;
      for (let k: number = 0; k < 5; k++) {
        const pos: number = k * cand + core;
        if (pos >= data.byteLength || data[pos] !== 0x47) {
          ok = false;
          break;
        }
      }
      if (ok) {
        physLen = cand;
        coreOff = core;
        detected = true;
        break;
      }
    }
    if (!detected) {
      throw new Error(`TS 分片同步字节错误：188/192/204 三种包长前 5 个包都对不上 0x47，分片不是标准 TS。头 32 字节 hex=${HlsDownloader.hexHead(data, 32)}，长度=${data.byteLength}`);
    }
    if (data.byteLength % physLen !== 0) {
      const rem: number = data.byteLength % physLen;
      throw new Error(`TS 分片同步字节错误：分片末尾存在不完整物理包，包长=${physLen}，分片长度=${data.byteLength}，残余字节=${rem}，残余起始偏移=${data.byteLength - rem}`);
    }
    if (physLen !== 188) {
      logInfo(`TS 分片包长非常规：${physLen} 字节（标准 188），按 ${physLen} 解析`);
    }
    for (let phys: number = 0; phys + physLen <= data.byteLength; phys += physLen) {
      const off: number = phys + coreOff;
      const coreEnd: number = off + 188;
      if (data[off] !== 0x47) {
        throw new Error(`TS 分片同步字节错误（偏移 ${off} 处不是 0x47），包长 ${physLen}。头 32 字节 hex=${HlsDownloader.hexHead(data, 32)}`);
      }
      const pusi: number = (data[off + 1] >> 6) & 1;
      const pid: number = ((data[off + 1] & 0x1f) << 8) | data[off + 2];
      const afc: number = (data[off + 3] >> 4) & 3;
      let payloadStart: number = off + 4;
      if (afc === 2 || afc === 3) {
        const afl: number = data[payloadStart];
        payloadStart += 1 + afl;
        if (payloadStart > coreEnd) {
          throw new Error(`TS 分片同步字节错误：adaptation field 长度越界，PID=${pid}，TS 核心偏移=${off}，包长=${physLen}，adaptation_field_length=${afl}，载荷起始偏移=${payloadStart}，核心末尾=${coreEnd}`);
        }
      }
      if (afc !== 1 && afc !== 3) {
        continue;
      }
      const payloadLen: number = coreEnd - payloadStart;
      if (payloadLen <= 0) {
        continue;
      }
      if (pusi === 1) {
        const prev: PesState | undefined = openPes.get(pid);
        if (prev) {
          if (prev.headerLeft > 0) {
            throw new Error(`TS PES 头未完成即遇到新 PUSI：PID=${pid}，TS 核心偏移=${off}，固定头已收集=${Math.max(0, 9 - prev.headerLeft)}/9，可选头剩余=${prev.headerLeft}`);
          }
          pesPackets.push(prev.pes);
          openPes.delete(pid);
        }
        if (payloadLen >= 4 && data[payloadStart] === 0 && data[payloadStart + 1] === 0 &&
          data[payloadStart + 2] === 1) {
          const streamId: number = data[payloadStart + 3];
          const isPes: boolean = (streamId >= 0xc0 && streamId <= 0xdf) ||
            (streamId >= 0xe0 && streamId <= 0xef) || streamId === 0xbd;
          if (isPes) {
            const idx: number = pesIndexByPid.get(pid) ?? 0;
            pesIndexByPid.set(pid, idx + 1);
            const pes: TsPesPacket = { pid: pid, streamId: streamId, spans: [], index: idx };
            let headerLeft: number = 9;
            let cursor: number = payloadStart;
            let remain: number = payloadLen;
            // 固定头 9 字节可能跨包：先收集，header_data_length 在第 9 字节
            if (remain >= 9) {
              headerLeft = 9 + data[payloadStart + 8];
            }
            const skip: number = Math.min(remain, headerLeft);
            cursor += skip;
            remain -= skip;
            headerLeft -= skip;
            if (remain > 0 && headerLeft === 0) {
              pes.spans.push({ off: cursor, len: remain });
            }
            openPes.set(pid, { pes: pes, headerLeft: headerLeft });
          }
        }
      } else {
        const cur: PesState | undefined = openPes.get(pid);
        if (cur) {
          let cursor: number = payloadStart;
          let remain: number = payloadLen;
          if (cur.headerLeft > 0) {
            // 跨包 PES 头：header_data_length 字节可能在本包内出现
            const skip: number = Math.min(remain, cur.headerLeft);
            cursor += skip;
            remain -= skip;
            cur.headerLeft -= skip;
          }
          if (remain > 0 && cur.headerLeft === 0) {
            cur.pes.spans.push({ off: cursor, len: remain });
          }
        }
      }
    }
    openPes.forEach((st: PesState): void => {
      pesPackets.push(st.pes);
    });
    return pesPackets;
  }

  /** r188 M-31：SAMPLE-AES 解密：fMP4 分片按样本 AES-128-CTR 解密，返回解密后的新缓冲。
   * 样本定位来自 moof/trun（senc 有则按子样本，未指定 IV 时用分片序号）；
   * 每样本 IV = 分片 IV + 样本序号（128 位大端加法）；senc 的 IV 优先。 */
  /** r751：拉取并解析 init 加密参数（schm/tenc/trex），带日志。 */
  private async fetchSampleAesInitInfo(task: DownloadTaskInfo, initUri: string,
    initByteRange: string): Promise<SampleAesInitInfo> {
    const initBuf: ArrayBuffer = await this.fetchInitSegment(initUri, initByteRange, task);
    const tracks: SampleAesTrackInfo[] =
      HlsDownloader.parseInitEncryption(new Uint8Array(initBuf));
    const parts: string[] = [];
    for (const t of tracks) {
      parts.push(`track=${t.trackId} scheme=${t.scheme} pattern=${t.cryptBlocks}/${t.skipBlocks} ivSize=${t.ivSize}`);
    }
    logInfo(`SAMPLE-AES init 加密参数: ${parts.join(', ')}`);
    return { tracks: tracks };
  }

  /** r751：按任务缓存 init 加密参数；拉取失败回 null 按 METHOD 默认 scheme。 */
  private async loadSampleAesInitInfo(task: DownloadTaskInfo,
    seg: HlsSegment): Promise<SampleAesInitInfo | null> {
    const initRef: string = this.sampleAesInitByTask.get(task.id) ?? '';
    if (initRef.length === 0) {
      return null;
    }
    const sep: number = initRef.indexOf('\n');
    const initUri: string = sep >= 0 ? initRef.substring(0, sep) : initRef;
    const initByteRange: string = sep >= 0 ? initRef.substring(sep + 1) : '';
    const cacheKey: string = `${task.id}\n${initUri}\n${initByteRange}`;
    if (this.sampleAesInitCache.has(cacheKey)) {
      return this.sampleAesInitCache.get(cacheKey) ?? null;
    }
    try {
      const info: SampleAesInitInfo =
        await this.fetchSampleAesInitInfo(task, initUri, initByteRange);
      this.sampleAesInitCache.set(cacheKey, info);
      return info;
    } catch (e) {
      logWarn(`SAMPLE-AES init 参数拉取失败，按 METHOD 默认 scheme 解: ${HlsDownloader.errorText(e)}`);
      this.sampleAesInitCache.set(cacheKey, null);
      return null;
    }
  }

  private static resolveTrackInfo(infos: SampleAesTrackInfo[],
    trackId: number): SampleAesTrackInfo | null {
    for (const info of infos) {
      if (info.trackId === trackId) {
        return info;
      }
    }
    return infos.length === 1 ? infos[0] : null;
  }

  /** r751：解析 init（moov）各轨 schm/tenc 与 trex 默认样本大小。 */
  private static parseInitEncryption(data: Uint8Array): SampleAesTrackInfo[] {
    const tracks: SampleAesTrackInfo[] = [];
    const trexSizes: Map<number, number> = new Map<number, number>();
    const walk = (start: number, end: number, depth: number,
      current: SampleAesTrackInfo | null): void => {
      if (depth > 8) {
        return;
      }
      const boxes: Fmp4Box[] = HlsDownloader.readBoxes(data, start, end);
      for (const box of boxes) {
        if (box.type === 'trak') {
          const info: SampleAesTrackInfo = {
            trackId: 0, scheme: '', cryptBlocks: 0, skipBlocks: 0,
            patternKnown: false, ivSize: 0, constantIv: null,
            isProtected: false, defaultSampleSize: 0
          };
          walk(box.contentStart, box.end, depth + 1, info);
          if (info.trackId !== 0 || info.scheme.length > 0) {
            tracks.push(info);
          }
        } else if (box.type === 'tkhd' && current !== null) {
          const version: number = data[box.contentStart];
          const idOff: number = box.contentStart + (version === 1 ? 20 : 12);
          if (idOff + 4 <= box.end) {
            current.trackId = HlsDownloader.u32be(data, idOff);
          }
        } else if (box.type === 'schm' && current !== null) {
          if (box.contentStart + 8 <= box.end) {
            current.scheme = String.fromCharCode(data[box.contentStart + 4],
              data[box.contentStart + 5], data[box.contentStart + 6],
              data[box.contentStart + 7]);
          }
        } else if (box.type === 'tenc' && current !== null) {
          const version: number = data[box.contentStart];
          let p: number = box.contentStart + 5;
          if (version > 0) {
            if (p < box.end) {
              current.cryptBlocks = (data[p] >> 4) & 0x0f;
              current.skipBlocks = data[p] & 0x0f;
              current.patternKnown = true;
            }
            p++;
          }
          if (p + 1 < box.end) {
            current.isProtected = data[p] !== 0;
            current.ivSize = data[p + 1];
            p += 2 + 16;
            if (current.ivSize === 0 && p < box.end) {
              const civSize: number = data[p];
              p++;
              if (civSize > 0 && p + civSize <= box.end) {
                const civ: Uint8Array = new Uint8Array(16);
                civ.set(data.subarray(p, p + Math.min(16, civSize)),
                  Math.max(0, 16 - civSize));
                current.constantIv = civ;
              }
            }
          }
        } else if (box.type === 'trex') {
          if (box.contentStart + 16 <= box.end) {
            const trackId: number = HlsDownloader.u32be(data, box.contentStart + 4);
            trexSizes.set(trackId, HlsDownloader.u32be(data, box.contentStart + 12));
          }
        } else if (box.type === 'moov' || box.type === 'mdia' ||
          box.type === 'minf' || box.type === 'stbl' || box.type === 'sinf' ||
          box.type === 'mvex' || box.type === 'encv' || box.type === 'enca' ||
          box.type === 'enct' || box.type === 'encs') {
          walk(box.contentStart, box.end, depth + 1, current);
        } else if (box.type === 'stsd') {
          walk(box.contentStart + 8, box.end, depth + 1, current);
        } else if (current !== null && box.end - box.contentStart > 8) {
          // encv/enca 等样本条目：内部 sinf 在固定头之后，递归扫描子盒
          walk(box.contentStart + 8, box.end, depth + 1, current);
        }
      }
    };
    walk(0, data.byteLength, 0, null);
    for (const t of tracks) {
      const sz: number | undefined = trexSizes.get(t.trackId);
      if (sz !== undefined) {
        t.defaultSampleSize = sz;
      }
      if (t.scheme.length === 0) {
        t.scheme = 'cenc';
      }
    }
    return tracks;
  }

  private async decryptSampleAesSegment(data: Uint8Array, seg: HlsSegment, task: DownloadTaskInfo): Promise<Uint8Array> {
    const key: Uint8Array = await this.getSampleAesKey(seg, task);
    const ivHex: string = seg.keyIv.length > 0 ? seg.keyIv : '00000000000000000000000000000000';
    const baseIv: Uint8Array = HlsDownloader.hexToBytes(ivHex);
    const initInfo: SampleAesInitInfo | null = await this.loadSampleAesInitInfo(task, seg);
    const samples: Fmp4Sample[] = HlsDownloader.parseSampleAesSamples(data, baseIv, initInfo);
    if (samples.length === 0) {
      throw new Error('SAMPLE-AES 分片不是 fMP4（找不到 moof/样本），无法按样本解密');
    }
    const out: Uint8Array = new Uint8Array(data);
    for (const s of samples) {
      if (s.start < 0 || s.length < 0 || s.start + s.length > data.byteLength) {
        throw new Error(`SAMPLE-AES 样本越界: start=${s.start} len=${s.length} 分片=${data.byteLength}`);
      }
      const info: SampleAesTrackInfo | null = initInfo ?
        HlsDownloader.resolveTrackInfo(initInfo.tracks, s.trackId) : null;
      if (s.hasExplicitIv && info === null && initInfo !== null) {
        throw new Error(`SAMPLE-AES 轨道 ${s.trackId} 带 senc 显式 IV，但 init 中找不到匹配的加密参数`);
      }
      let scheme: string = info && info.scheme.length > 0 ? info.scheme :
        (seg.keyMethod === 'SAMPLE-AES-CTR' ? 'cenc' : 'cbcs');
      if (seg.keyMethod === 'SAMPLE-AES-CTR' && scheme === 'cbcs') {
        scheme = 'cens';
      }
      if (scheme !== 'cenc' && scheme !== 'cens' && scheme !== 'cbc1' && scheme !== 'cbcs') {
        throw new Error(`SAMPLE-AES 不支持的加密 scheme: ${scheme}`);
      }
      const ranges: TsSpan[] = [];
      if (s.subsamples.length > 0) {
        let sum: number = 0;
        let cursor: number = 0;
        for (const sub of s.subsamples) {
          sum += sub.clear + sub.encrypted;
          if (sub.encrypted > 0) {
            ranges.push({ off: cursor + sub.clear, len: sub.encrypted });
          }
          cursor += sub.clear + sub.encrypted;
        }
        if (sum !== s.length) {
          throw new Error(`SAMPLE-AES 子样本长度和 ${sum} 与样本长 ${s.length} 不符，拒绝解密`);
        }
      } else if (s.length > 0) {
        ranges.push({ off: 0, len: s.length });
      }
      const isPattern: boolean = scheme === 'cbcs' || scheme === 'cens';
      const cryptBlocks: number = info && info.patternKnown ? info.cryptBlocks : 1;
      const skipBlocks: number = info && info.patternKnown ? info.skipBlocks : 9;
      const blocks: BlockRef[] = [];
      for (const range of ranges) {
        if (isPattern) {
          for (const off of HlsDownloader.patternBlockOffsets(range.off, range.len,
            cryptBlocks, skipBlocks)) {
            blocks.push({ off: off, len: 16 });
          }
        } else {
          for (let off: number = range.off; off < range.off + range.len; off += 16) {
            const len: number = Math.min(16, range.off + range.len - off);
            if (scheme === 'cbc1' && len < 16) {
              break;
            }
            blocks.push({ off: off, len: len });
          }
        }
      }
      if (blocks.length === 0) {
        continue;
      }
      let totalEnc: number = 0;
      for (const b of blocks) {
        totalEnc += b.len;
      }
      const encBuf: Uint8Array = new Uint8Array(totalEnc);
      let p: number = 0;
      for (const b of blocks) {
        encBuf.set(data.subarray(s.start + b.off, s.start + b.off + b.len), p);
        p += b.len;
      }
      const useCtr: boolean = scheme === 'cenc' || scheme === 'cens';
      const dec: Uint8Array = useCtr ?
        await this.decryptCtr(key, s.iv, encBuf) :
        await this.decryptCbc(key, s.iv, encBuf);
      let q: number = 0;
      for (const b of blocks) {
        out.set(dec.subarray(q, q + b.len), s.start + b.off);
        q += b.len;
      }
    }
    return out;
  }

  /** r188 M-31：AES-128-CTR 解密（SAMPLE-AES 用，无填充；CTR 解密 = 加密，都是与密钥流异或） */
  private async decryptCtr(key: Uint8Array, iv: Uint8Array, data: Uint8Array): Promise<Uint8Array> {
    const keyGen = cryptoFramework.createSymKeyGenerator('AES128');
    const symKey = await keyGen.convertKey({ data: key } as cryptoFramework.DataBlob);
    const cipher = cryptoFramework.createCipher('AES128|CTR|NoPadding');
    const ivParams: cryptoFramework.IvParamsSpec = { algName: 'IvParamsSpec', iv: { data: iv } };
    await cipher.init(cryptoFramework.CryptoMode.DECRYPT_MODE, symKey, ivParams);
    const out = await cipher.doFinal({ data } as cryptoFramework.DataBlob);
    return new Uint8Array(out.data);
  }

  /** r188 M-31：大端读 u32（不用 DataView，避免引入未验证过的 API） */
  private static u32be(data: Uint8Array, off: number): number {
    return (((data[off] << 24) | (data[off + 1] << 16) | (data[off + 2] << 8) | data[off + 3]) >>> 0);
  }

  /** r188 M-31：大端读 u16 */
  private static u16be(data: Uint8Array, off: number): number {
    return ((data[off] << 8) | data[off + 1]);
  }

  /** r188 M-31：大端读有符号 i32（trun 的 data-offset 是有符号的） */
  private static i32be(data: Uint8Array, off: number): number {
    return ((data[off] << 24) | (data[off + 1] << 16) | (data[off + 2] << 8) | data[off + 3]);
  }

  /** r188 M-31：128 位大端 IV + 小整数（样本序号），返回新 IV */
  private static addIvCounter(base: Uint8Array, add: number): Uint8Array {
    const out: Uint8Array = new Uint8Array(base);
    let remaining: number = add;
    let i: number = 15;
    while (i >= 0 && remaining > 0) {
      const sum: number = out[i] + (remaining % 256);
      out[i] = sum % 256;
      remaining = Math.floor(remaining / 256) + Math.floor(sum / 256);
      i--;
    }
    return out;
  }

  /** r188 M-31：遍历 [start, end) 里的 fMP4 盒子（size + type），返回盒子表 */
  private static readBoxes(data: Uint8Array, start: number, end: number): Fmp4Box[] {
    const boxes: Fmp4Box[] = [];
    let off: number = start;
    while (off < end) {
      if (boxes.length >= 20000) {
        throw new Error('fMP4 盒子数超过上限，拒绝解析');
      }
      if (off + 8 > end) {
        throw new Error(`fMP4 盒子头截断: 剩余 ${end - off} 字节不足一个盒子头`);
      }
      let size: number = HlsDownloader.u32be(data, off);
      const type: string = String.fromCharCode(data[off + 4], data[off + 5], data[off + 6], data[off + 7]);
      let header: number = 8;
      if (size === 1) {
        if (off + 16 > end) {
          throw new Error(`fMP4 盒子 ${type} 头截断`);
        }
        const high: number = HlsDownloader.u32be(data, off + 8);
        if (high !== 0) {
          throw new Error(`fMP4 盒子过大: ${type}`);
        }
        size = HlsDownloader.u32be(data, off + 12);
        header = 16;
      } else if (size === 0) {
        size = end - off;
      }
      if (size < header || off + size > end) {
        throw new Error(`fMP4 盒子 ${type} 大小非法: size=${size} 剩余=${end - off}`);
      }
      boxes.push({ type: type, start: off, contentStart: off + header, end: off + size });
      off += size;
    }
    return boxes;
  }

  /** r751：按 tenc 的 ivSize/constantIv 解析 senc；结构非法回 null。 */
  private static tryParseSenc(data: Uint8Array, start: number, end: number,
    flags: number, ivSize: number,
    constantIv: Uint8Array | null): Fmp4SencEntry[] | null {
    if (start + 8 > end) {
      return null;
    }
    const count: number = HlsDownloader.u32be(data, start + 4);
    if (count > 200000) {
      return null;
    }
    const hasSub: boolean = (flags & 0x000002) !== 0;
    let p: number = start + 8;
    const entries: Fmp4SencEntry[] = [];
    for (let i: number = 0; i < count; i++) {
      const iv: Uint8Array = new Uint8Array(16);
      let hasExplicitIv: boolean = false;
      if (ivSize > 0) {
        if (p + ivSize > end) {
          return null;
        }
        iv.set(data.subarray(p, p + Math.min(16, ivSize)),
          Math.max(0, 16 - ivSize));
        p += ivSize;
        hasExplicitIv = true;
      } else if (constantIv !== null) {
        iv.set(constantIv);
      }
      const subs: Fmp4Subsample[] = [];
      if (hasSub) {
        if (p + 2 > end) {
          return null;
        }
        const subCount: number = HlsDownloader.u16be(data, p);
        p += 2;
        for (let sIdx: number = 0; sIdx < subCount; sIdx++) {
          if (p + 6 > end) {
            return null;
          }
          subs.push({
            clear: HlsDownloader.u16be(data, p),
            encrypted: HlsDownloader.u32be(data, p + 2)
          });
          p += 6;
        }
      }
      entries.push({ iv: iv, subsamples: subs, hasExplicitIv: hasExplicitIv });
    }
    return entries;
  }

  private static parseSampleAesSamples(data: Uint8Array, baseIv: Uint8Array,
    initInfo: SampleAesInitInfo | null = null): Fmp4Sample[] {
    const samples: Fmp4Sample[] = [];
    const top: Fmp4Box[] = HlsDownloader.readBoxes(data, 0, data.byteLength);
    const mdatRanges: TsSpan[] = [];
    for (const box of top) {
      if (box.type === 'mdat') {
        mdatRanges.push({ off: box.contentStart, len: box.end - box.contentStart });
      }
    }
    for (const box of top) {
      if (box.type !== 'moof') {
        continue;
      }
      const moofStart: number = box.start;
      const moofChildren: Fmp4Box[] = HlsDownloader.readBoxes(data, box.contentStart, box.end);
      let prevTrafDataEnd: number = -1;
      let trafIndex: number = 0;
      for (const traf of moofChildren) {
        if (traf.type !== 'traf') {
          continue;
        }
        const trafChildren: Fmp4Box[] = HlsDownloader.readBoxes(data, traf.contentStart, traf.end);
        let trackId: number = 0;
        let hasBaseDataOffset: boolean = false;
        let baseDataOffset: number = 0;
        let defaultBaseIsMoof: boolean = false;
        let defaultSampleSize: number = 0;
        const truns: Fmp4Trun[] = [];
        let sencBox: Fmp4Box | null = null;
        for (const child of trafChildren) {
          if (child.type === 'tfhd') {
            const vflags: number = HlsDownloader.u32be(data, child.contentStart);
            const flags: number = vflags & 0xffffff;
            trackId = HlsDownloader.u32be(data, child.contentStart + 4);
            let p: number = child.contentStart + 8;
            if ((flags & 0x000001) !== 0) {
              const high: number = HlsDownloader.u32be(data, p);
              const low: number = HlsDownloader.u32be(data, p + 4);
              if (high !== 0) {
                throw new Error('fMP4 base-data-offset 超出范围');
              }
              hasBaseDataOffset = true;
              baseDataOffset = low;
              p += 8;
            }
            if ((flags & 0x000002) !== 0) {
              p += 4;
            }
            if ((flags & 0x000008) !== 0) {
              p += 4;
            }
            if ((flags & 0x000010) !== 0) {
              defaultSampleSize = HlsDownloader.u32be(data, p);
              p += 4;
            }
            if ((flags & 0x000020) !== 0) {
              p += 4;
            }
            defaultBaseIsMoof = (flags & 0x020000) !== 0;
          } else if (child.type === 'trun') {
            const vflags: number = HlsDownloader.u32be(data, child.contentStart);
            const flags: number = vflags & 0xffffff;
            const count: number = HlsDownloader.u32be(data, child.contentStart + 4);
            if (count > 100000) {
              throw new Error(`SAMPLE-AES trun 样本数超过上限: ${count}`);
            }
            let p: number = child.contentStart + 8;
            let hasDataOffset: boolean = false;
            let dataOffset: number = 0;
            if ((flags & 0x000001) !== 0) {
              hasDataOffset = true;
              dataOffset = HlsDownloader.i32be(data, p);
              p += 4;
            }
            if ((flags & 0x000004) !== 0) {
              p += 4;
            }
            const sizes: number[] = [];
            for (let i: number = 0; i < count; i++) {
              if ((flags & 0x000100) !== 0) {
                p += 4;
              }
              let sz: number = defaultSampleSize;
              if ((flags & 0x000200) !== 0) {
                sz = HlsDownloader.u32be(data, p);
                p += 4;
              }
              if ((flags & 0x000400) !== 0) {
                p += 4;
              }
              if ((flags & 0x000800) !== 0) {
                p += 4;
              }
              if (p > child.end) {
                throw new Error('SAMPLE-AES trun 盒子截断，拒绝解析');
              }
              sizes.push(sz);
            }
            truns.push({ hasDataOffset: hasDataOffset, dataOffset: dataOffset, sizes: sizes });
          } else if (child.type === 'senc') {
            sencBox = child;
          }
        }
        const info: SampleAesTrackInfo | null = initInfo ?
          HlsDownloader.resolveTrackInfo(initInfo.tracks, trackId) : null;
        if (defaultSampleSize === 0 && info !== null && info.defaultSampleSize > 0) {
          defaultSampleSize = info.defaultSampleSize;
          for (const t of truns) {
            for (let i: number = 0; i < t.sizes.length; i++) {
              if (t.sizes[i] === 0) {
                t.sizes[i] = defaultSampleSize;
              }
            }
          }
        }
        let totalSamples: number = 0;
        for (const t of truns) {
          totalSamples += t.sizes.length;
        }
        if (samples.length + totalSamples > 200000) {
          throw new Error(`SAMPLE-AES 单分片样本总数超过上限: ${samples.length + totalSamples}`);
        }
        let sencEntries: Fmp4SencEntry[] = [];
        if (sencBox !== null) {
          const vflags: number = HlsDownloader.u32be(data, sencBox.contentStart);
          const flags: number = vflags & 0xffffff;
          const ivSize: number = info !== null ? info.ivSize : 16;
          const parsed: Fmp4SencEntry[] | null = HlsDownloader.tryParseSenc(
            data, sencBox.contentStart, sencBox.end, flags, ivSize,
            info !== null ? info.constantIv : null);
          if (parsed === null) {
            throw new Error(info !== null ?
              `SAMPLE-AES senc 解析失败（ivSize=${ivSize}），拒绝解密` :
              'SAMPLE-AES senc 解析失败且 init 加密参数不可确定，拒绝解密');
          }
          if (parsed.length !== totalSamples) {
            throw new Error(`SAMPLE-AES senc 样本数 ${parsed.length} 与 trun 总数 ${totalSamples} 不符，拒绝解密`);
          }
          sencEntries = parsed;
        }
        // 残余 8411：tfhd 未指定 base-data-offset 且未设
        // default-base-is-moof 时，首个 traf 隐式基址为 moof 起点，
        // 后续 traf 按前一轨片段数据结束位置推导，不能用 moofEnd。
        let base: number;
        if (hasBaseDataOffset) {
          base = baseDataOffset;
        } else if (defaultBaseIsMoof || trafIndex === 0) {
          base = moofStart;
        } else {
          base = prevTrafDataEnd >= 0 ? prevTrafDataEnd : moofStart;
        }
        let cursor: number = base;
        let sampleIndex: number = 0;
        let trafDataEnd: number = base;
        for (const trun of truns) {
          const dataStart: number = trun.hasDataOffset ? base + trun.dataOffset : cursor;
          let off: number = dataStart;
          for (let i: number = 0; i < trun.sizes.length; i++) {
            const len: number = trun.sizes[i];
            if (off < 0 || len < 0 || off + len > data.byteLength) {
              throw new Error(`SAMPLE-AES 样本定位越界: start=${off} len=${len} 分片=${data.byteLength}`);
            }
            if (mdatRanges.length > 0 && len > 0) {
              let inMdat: boolean = false;
              for (const range of mdatRanges) {
                if (off >= range.off && off + len <= range.off + range.len) {
                  inMdat = true;
                  break;
                }
              }
              if (!inMdat) {
                throw new Error(`SAMPLE-AES 样本超出 mdat 载荷区间: start=${off} len=${len}`);
              }
            }
            const senc: Fmp4SencEntry | undefined =
              sampleIndex < sencEntries.length ? sencEntries[sampleIndex] : undefined;
            const iv: Uint8Array = senc ? senc.iv :
              (info !== null && info.constantIv !== null ? info.constantIv :
                HlsDownloader.addIvCounter(baseIv, sampleIndex));
            samples.push({
              start: off, length: len, iv: iv,
              subsamples: senc ? senc.subsamples : [],
              trackId: trackId,
              hasExplicitIv: senc ? senc.hasExplicitIv : false
            });
            off += len;
            sampleIndex++;
          }
          cursor = off;
          if (off > trafDataEnd) {
            trafDataEnd = off;
          }
        }
        prevTrafDataEnd = trafDataEnd;
        trafIndex++;
      }
    }
    return samples;
  }

  /** 整分片 AES-CBC 解密（AES-128 / AES-256，密钥长度决定算法） */
  private async decryptSegment(data: Uint8Array, seg: HlsSegment, task: DownloadTaskInfo): Promise<Uint8Array> {
    const headers: Record<string, string> = this.headersFor(task, seg.keyUri);
    let key: Uint8Array | undefined = this.keyCache.get(seg.keyUri);
    if (!key) {
      const keyBuffer: ArrayBuffer = await this.fetchKeyBuffer(seg.keyUri, headers, task);
      key = new Uint8Array(keyBuffer);
      // r186 M-31：AES-256 密钥 32 字节，AES-128 密钥 16 字节，其他长度都非法
      if (key.byteLength !== 16 && key.byteLength !== 32) {
        throw new Error(`密钥长度异常: ${key.byteLength} 字节，应为 16（AES-128）或 32（AES-256）字节`);
      }
      this.keyCache.set(seg.keyUri, key);
    }
    const ivHex: string = seg.keyIv.length > 0 ? seg.keyIv : '00000000000000000000000000000000';
    const iv: Uint8Array = HlsDownloader.hexToBytes(ivHex);
    // r186 M-31：密钥 32 字节走 AES-256，16 字节走 AES-128
    const alg: string = key.byteLength === 32 ? 'AES256' : 'AES128';
    const keyGen = cryptoFramework.createSymKeyGenerator(alg);
    const symKey = await keyGen.convertKey({ data: key } as cryptoFramework.DataBlob);
    const cipher = cryptoFramework.createCipher(`${alg}|CBC|PKCS7`);
    const ivParams: cryptoFramework.IvParamsSpec = { algName: 'IvParamsSpec', iv: { data: iv } };
    await cipher.init(cryptoFramework.CryptoMode.DECRYPT_MODE, symKey, ivParams);
    const out = await cipher.doFinal({ data } as cryptoFramework.DataBlob);
    return new Uint8Array(out.data);
  }

  /** 十六进制字符串转字节数组 */
  private static hexToBytes(hex: string): Uint8Array {
    const clean: string = hex.replace(/^0[xX]/, '');
    if (clean.length % 2 !== 0 || !/^[0-9a-fA-F]*$/.test(clean)) {
      throw new Error(`十六进制字符串非法（长度 ${clean.length}），拒绝转换`);
    }
    const len: number = clean.length / 2;
    const out: Uint8Array = new Uint8Array(len);
    for (let i = 0; i < len; i++) {
      out[i] = parseInt(clean.substring(i * 2, i * 2 + 2), 16);
    }
    return out;
  }

  private static sleep(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      setTimeout(resolve, ms);
    });
  }
}
