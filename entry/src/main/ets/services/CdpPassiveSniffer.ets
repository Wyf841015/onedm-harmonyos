/**
 * 被动旁听抄分片器（r516，实验通道）：不发任何新请求——让页面里的播放器
 * 自己播，用 CDP Network 域旁听它发出的分片请求，响应完成后用
 * Network.getResponseBody 把响应体抄出来落盘当分片文件。
 *
 * 背景：jd60 一类 CDN 的门禁已证认「请求须由真实浏览器页面会话发出」
 * （r513–r515 + uTLS 全指纹真机验证：Cookie/UA/Referer、TLS 整形、完整
 * Chrome 指纹重发、CDP 合成新请求全被 403）。GitHub 复查（2026-12-05）
 * 亦证全球公开打法收敛在浏览器内，其中「被动旁听响应体」与 OneDM 已败的
 * 「CDP 合成请求」本质不同：合成是拿 CDP 发新请求（被拒理所当然），旁听
 * 是只抄播放器本人请求的响应体——CDN 看到的只有播放器自己的子资源请求，
 * 请求层无可拒之物。
 *
 * 与 CdpFetcher 的关系：完全独立的第二条 CDP 连接（自有 WebSocket、
 * 自有 Network.enable），不碰它的合成取流逻辑；它连不上/不工作时本通道
 * 干净失败，由 HlsDownloader 的浏览器上下文链降级到原有各级。
 *
 * 覆盖策略：播放器只缓冲播放点附近——会话先正常播放起步，再做定点跳播
 * 扫掠：按清单累计时长逐段 seek 到尚未覆盖的分片区间逼播放器去取，
 * 静音 + 8 倍速；扫掠有总时长上限（12 分钟）与连续无收获熔断（3 次），
 * 覆盖不全如实记缺片数并以失败收尾（上层降级兜底），不假装下完。
 * 播放器控制走 CDP Runtime 域：在各 frame 的执行上下文里探 video 元素
 * （123av 的播放器在跨域 iframe 里，页面主世界 JS 够不着，CDP 上下文可以）。
 * Runtime 不可用/找不到 video 时降为纯被动监听（播放器自己在播也能抄）。
 *
 * 落盘口径：抄到的响应体先写临时文件 .hls_sniff_<任务id>_<分片序号>.tmp
 * （与既有分片临时文件同目录同口径），waitSegment 把路径交给调用方读走；
 * 任务结束 stopSession 时清掉未被消费的残留文件。
 *
 * r518：播放器宿主从浏览器页改为根层常驻隐藏 Web（services/SniffHost.ets +
 * components/SniffHostWeb.ets）——会话开始时把任务来源页载入宿主、CDP 目标
 * 锁定宿主页（URL 片段标记/导航前快照/旧口径三层），用户回首页/切页签时
 * 播放器不死；会话独占（另一任务占用中只回「旁听等待」、不互踩关闭）；
 * 会话收尾统一置空宿主页释放播放器；20 秒宿主心跳供真机判读隐藏态节流。
 *
 * r520（纯诊断）：r519 真机出现「宿主会话完整启动、播放器在播、40+ 秒零
 * 抄取」——匹配器落选全程静默，连一条响应都没记，无从判读。本轮只加
 * 观测、不改行为：响应样本（前 30 条，含未匹配）、分片样响应落选原因
 * （前 20 条，写明期望/实际）、心跳增补 buffered/readyState/页面可见性
 * 与各 type 响应计数、seek 后 10 秒无新抄取的现场行（buffered + 最近
 * 5 条样本）。匹配规则、扫掠节奏、会话/独占/让行、心跳周期全部不变。
 *
 * r521（修 r520 定性的时序盲区）：r520 真机判定——宿主播放器取片 URL 与
 * 清单逐字一致、能抄到全靠 enable 是否赶在载页完成前生效：第 0 片是载页
 * 流量，在「已起播」之前就已发出；播放器已缓冲的片不会再发请求，扫掠
 * 死等第 0 片、3 次无收获熔断（r519 的 0/1972 即此）。本轮改时序：
 * ①CDP 预挂载——会话开始先认出宿主目标（片段标记 / 唯一空白目标）连上
 * 并完成 Network/Runtime.enable，然后才让宿主导航到来源页（已在该页
 * 则重载），播放器从第一条请求起就在监听内；认不出目标时退回旧序
 * （载页→连接），但连接后补一次重载把载页期已发的首批请求逼出来重发。
 * ②扫掠解死结——一轮无收获且目标片已在播放器 buffered 内（不会再有
 * 请求）时，重载宿主页逼出请求，本轮不计无收获（会话级上限 3 次，
 * 超限后回到原计数，防页面真坏掉时无限重载）。r520 诊断日志全部保留。
 *
 * r522（后台保活接入）：会话建立成功后调 SniffBackgroundKeepAlive.acquire()
 * （AVSession + AUDIO_PLAYBACK 长时任务，媒体后台播放正门），endSession
 * 统一出口调 release() 成对释放；申请失败只降级、绝不让会话失败。
 *
 * r525（修 r524 真机两故障）：①匹配器改按路径认片——r524 真机：清单主机名
 * hunter-blog、宿主播放器本次被 CDN 分到 softtruepath 取片，路径逐字相同
 * 仅主机名不同，全 URL 精确比对全数落选、抄取恒 0（重载掷回同主机名才
 * 抄到第 0 片）。urlToIndex 的键与响应查找统一改 pathname+search：任务
 * 自身清单内每片路径全串唯一（令牌目录 + 唯一文件名），主机名轮换只是
 * 同一片的另一个投递地址，按路径比对不会串片；主机名不同只记一行信息
 * 日志，不再是落选理由。BYTERANGE 分片在 HlsDownloader 入口已判死不进
 * 旁听（多片共用一个地址），不受影响。②重载后控制权重捕获——定性：
 * tryReloadBreak 在 await reloadPage（等 onPageEnd）之后才清 contexts，
 * 而新页面的 executionContextCreated 在重载等待期间就已登记进表，清表
 * 把新上下文一并抹掉、之后不会再有补发事件，枚举恒 0、控制权永不恢复。
 * 修法：清理（requestIndex/contexts/播放器指针）全部移到重载之前；另在
 * discoverPlayer 里加兜底——登记表为空时补发 Runtime.disable→enable，
 * 逼浏览器重播全部在存上下文的 created 事件，任何丢事件场景可自愈。
 *
 * r527（真机诊断包，用户批准）：1DM+ 的自发请求能过 surrit 门禁、OneDM 原生
 * 请求却 403——门禁必有某种自发请求画像可过。本轮在旁听会话内加一组「请求
 * 画像探针」定位差异：①旁听 Network.requestWillBeSent，把第一个被匹配到的
 * 播放器分片请求的完整请求头连同 URL 暂存（只记头名、Cookie 值不进日志）；
 * ②首片抄取成功后（画像已捕获、会话/Cookie 仍新鲜）用刚抄到的那片 URL 发
 * 原生 GET 探针电池，每探针相对参照只变一个变量：P0 基线（现行会话头
 * UA+Referer+Cookie，HlsDownloader 在 startSession 时按 sessionHeadersFor
 * 口径算好交来）、P1 全量复刻播放器请求头、P2=P1 去 Cookie、P3=P1 去全部
 * Sec-Fetch-*、P4=P1 去全部 sec-ch-ua*、P5=P0 只加播放器实际的 Sec-Fetch
 * 三件套；③电池串行跑、单探针失败只记日志不中断电池与会话，结束打一行
 * 「诊断汇总」。探针代码集中在本文件 r527 段落与会话的 diag* 字段里，
 * 定位后可整体拆除；既有旁听行为路径一概不动。
 *
 * r528（修 r527 真机「播放器发现抓错目标」）：missav 页内有多个 video，
 * 旧 discoverPlayer 按启发序探到第一个含 video 的上下文就收——抓中的是
 * 广告组件的 video（dur=0、buf 空），真播放器在页面主上下文里反而排在
 * 最后从未被探；扫掠对着假目标 seek 三轮、三振出局 0/3598，且全程零
 * 匹配分片响应。帮凶：宿主页重载 25 秒超时、会话在半载入页面上继续。
 * 本轮只改发现逻辑（通用规则、无站点特判）：
 * ①多候选枚举与打分——枚举全部含 video 的上下文，逐个采集该帧内最佳
 * video（时长最长者）的 duration/readyState/paused/buffered，打分排序：
 * 该 frame 已发出与任务分片路径匹配的请求/响应（Network 事件 frameId
 * 与 Runtime 上下文 auxData.frameId 关联）为最强信号，其次 duration>0、
 * buffered 非空、readyState；逐候选打一行判读日志。
 * ②抓错可换——选中候选起播后过了宽限期（正常 15 秒）duration 仍为 0
 * 且宽限内无任何匹配分片响应，判「抓错目标」：不消耗扫掠三振次数，
 * 自动切换下一个候选；候选轮完仍无匹配流量才回到既有三振收尾。
 * ③持续复评——首片抄到之前，扫掠循环按约心跳周期复评全部候选，出现
 * 严格更优者（真播放器晚就绪、duration 后来出现、或某帧已有匹配流量）
 * 中途切换并打日志；被判抓错的候选降权，但它日后出现 duration/流量时
 * 可被复评重新选中（半载入页面上真播放器可能只是晚熟）。
 * ④半载入容忍——宿主页连接后重载未成（页面半载入）时置 halfLoaded：
 * 抓错宽限放宽到 45 秒、复评周期放宽到 30 秒、无控制权收尾放宽到
 * 3 倍，放宽状态打日志明示。
 * 控制/心跳/缓冲判定统一改用「选中候选在其帧内的 video 序号」（单
 * video 帧恒为 0，与旧 vs[0] 口径等价）；jd60 单播放器路径等价不变；
 * r525 上下文自愈、r527 探针电池均未动。
 *
 * r529（探针与抄取解耦 + 新增 P6，用户批准）：r527/r528 两轮真机探针都没
 * 跑成——电池挂在「首片抄取成功」之后，而 missav 上播放器实际在拉
 * 640x360 变体、任务期望 842x480，零抄取，电池永远等不到点火。本轮只动
 * 诊断触发与目标，不碰变体处理本身：
 * ①触发解耦——电池改在「播放器分片请求头捕获成功」那一刻点火（每会话
 * 一次的守卫不变），目标 URL 改用刚捕获到的那条播放器请求地址（同为
 * 门禁后的分片，判别效力与抄到的那片等价）；抄取点火点删除。
 * ②捕获门放宽（仅诊断）——旧捕获要求请求路径与任务分片逐字命中，missav
 * 上 640 请求永不命中 842 清单、连头都捕获不到。本轮在精确未命中时多查
 * 一张「兄弟变体」表（祖父目录+文件名 → 分片序号，建会话时从任务清单
 * 派生）：同主清单、异变体目录、同名文件的请求也认作播放器分片请求，
 * 只喂画像捕获与探针触发；抄取匹配（urlToIndex）与 r528 流量帧信号
 * 口径一概不变。
 * ③新增 P6「1DM+ 配方」——按 1DM+ 18.2 反编译实证的头构建器：任务 UA、
 * Accept: * / *、Accept-Encoding: identity、Pragma: no-cache、
 * Cache-Control: no-cache, no-store, must-revalidate、Referer=来源页、
 * Origin 由 Referer 派生、Cookie 在探针执行时刻现读 ArkWeb 全局存储
 * （模拟 1DM+ 每请求现读 CookieManager；现读拿不到时退 P0 存量并记日志
 * 注明）。汇总行尾部追加 P6。
 *
 * r530（新增 P7 指纹探针，用户批准并批准运行 utls-smoke 工具链重编）：
 * r529 真机两轮实证——原生 http 七种请求头画像（P0–P6）对 surrit 分片
 * 全 403，播放器真实分片请求头仅 UA+Referer 两项，门禁不看重请求头，
 * 剩余假设只剩传输层指纹。本轮在电池尾部串行追加 P7：不走原生栈，
 * 改走 libfetcher.so（Go + tls-client Chrome_152 指纹，即 2026-12-05
 * utls-smoke 的工具链产物、按探针口径小改重编：只带 UA/Referer/Cookie、
 * 无 Range、重定向≤3）对同一条捕获 URL 直取，UA/Referer 用捕获到的
 * 播放器实际值、Cookie 用 P0 存量。P7 过（2xx）＝指纹即门禁判据、直拉
 * 通道存在；P7 也 403＝门禁比 TLS 指纹更细。通道经 UtlsProbeBridge
 * 动态 import 接入，加载失败只记 P7 异常、旁听主链零回退。汇总行尾部
 * 追加 P7。
 *
 * r531（修「真播放器就绪不稳」，用户拍板先修这个；P7 触发点解耦不在
 * 本轮）：三轮真机对照——成功轮（r528）发现时真播放器已 dur=14392；
 * 失败轮（r527/r530）宿主页全程零清单主机请求、真播放器候选 dur 恒 0
 * 根本没初始化，r530 轮发现还在全零平局时按旧启发（页面域排最后）
 * 先抓中广告候选，45 秒后抓错切换换到的真播放器仍未就绪，会话随即
 * 三振、探针因无分片请求可捕获整组未启动。本轮只改发现前段：
 * ①等待就绪状态——发现时全部候选未就绪（dur 均为 0、无分片流量、
 * 无清单主机请求）时不锁死候选开扫：进入等待（不计三振、不判抓错），
 * 按复评周期重枚举，任一候选就绪（dur>0 / 其 frame 已发分片请求 /
 * 已向清单主机发过请求）或本会话已抄到片即转入正常扫掠；上限正常
 * 90 秒、半载入 180 秒，到限仍无就绪按既有失败口径继续。
 * ②平局裁决——全零平局时来源页同源候选优先，其次沿用旧启发序；
 * 非零平局与打分本身不变（dur 大的真播放器靠分数碾压）。
 * ③主动唤醒——等待期每轮对最优候选（源页同源优先）经 Runtime 做
 * scrollIntoView + 静音 play() 并回读 visibilityState/networkState/
 * readyState；等待过半仍无任何清单主机请求（播放器脚本多半没跑）
 * 时重载宿主页一次（清理前置口径同解死结）再继续等。
 * ④等待判读行——每轮一行：已等秒数、最优候选 origin/dur/rs/ns、
 * 其 frame 是否已发清单主机请求、可见性，据此区分「脚本没跑」
 * 「清单拉了但没挂源」「已就绪但发现没认」。
 * 为 ①④ 新增会话信号 playlistHostFrames（已向清单主机发过请求的
 * frameId 集合；在 onResponseReceived 里按主机名记录，与 r528 的
 * 分片流量信号 trafficFrames 分开记，不改既有打分）。r528 打分/
 * 抓错/复评、r525 自愈、r527–r530 探针行为一律未动。
 *
 * 日志纪律（前缀统一「旁听」，便于筛选）：Network.enable 成败、首次监听
 * 到分片响应、getResponseBody 首片成功/每片失败（原文）、跳播扫掠每步与
 * 覆盖率、最终「旁听完成 X/Y 片」一行结论。成功抄取只在首片与每满 10 片
 * 时记一行聚合，避免把运行日志（导出上限约 800 条）刷爆。
 *
 * r547（旁听地址表自愈，用户批准）：r546 真机定案的下半场——第 854 片
 * 不是「认片口径」问题而是「地址本身脱钩」：存量清单正文是抓取当刻的
 * 快照，该片登记地址今日已 404（uTLS 直拉实证）、宿主 CDP 按存量地址
 * 补抓 403；而播放器在会话里用现行地址请求该片回 200（被落选——现行
 * 地址与登记地址在文件名层即不同，三级容错也认不下），其后现行地址又
 * 迅速转 403——可取窗口很短。会话里播放器现拉的媒体清单（video.m3u8 /
 * v.m3u8）此前只以落选样本出现、从未被利用。本轮只加地址刷新，不动
 * r546 认片三级与看门狗口径：
 * ①会话内清单刷新——监听到与任务同目录/同变体（父目录）的媒体清单
 * 响应（.m3u8 / mpegurl）时取其正文，按序号解析分片地址序列：总数与
 * 存量不一致整表不刷新（防串片）；主清单（含 STREAM-INF）跳过；只
 * 更新未抄片的登记地址并重建全部认片索引，逐片打「清单刷新」日志；
 * 刷新后的现行地址另存静态表（跨会话存活，与 r539 结论表同款），供
 * HlsDownloader 的看门狗/补片链取用。刷新是事件驱动：清单响应在宿主
 * 页载入阶段就到（样本 #1–#3 期），正文一到即处理，通常赶在起播/首轮
 * 扫掠之前落表。
 * ②落选 200 候选地址——分片样响应落选但状态 2xx 且路径落在期望目录
 * 内时，按扫掠当前目标序号把其完整地址记为该片的候选现行地址（静态
 * 表，每片每会话一行日志）；序号归属拿不准（无扫掠目标/目标已抄）
 * 时不记。看门狗补抓在清单刷新未生效时先试候选、再回现行/存量地址。
 */
import webSocket from '@ohos.net.webSocket';
import webview from '@ohos.web.webview';
import http from '@ohos.net.http';
import util from '@ohos.util';
import fs from '@ohos.file.fs';
import { BusinessError } from '@ohos.base';
import { logInfo, logWarn } from '../utils/Logger';
import { resolveUrl } from '../utils/UrlUtils';
import { WebViewFetcher } from './WebViewFetcher';
import { SniffHost } from './SniffHost';
import { SniffBackgroundKeepAlive } from './SniffBackgroundKeepAlive';
import { BackgroundRunner } from './BackgroundRunner';
import { taskpool } from '@kit.ArkTS';
import { sniffBodyToFile, SniffBodyResult } from './SniffBodyWorker';
import { encodeCp1252Block } from './SniffBodyCodec';
import { BrowserGateHosts } from './BrowserGateHosts';

/** 旁听需要的分片信息（HlsDownloader 从解析好的清单里给） */
export interface PassiveSegmentInfo {
  index: number;
  uri: string;
  duration: number;
}

interface CdpTargetInfo {
  id: string;
  url: string;
  wsUrl: string;
  title: string;
}

interface PendingCmd {
  resolve: (resultJson: string) => void;
  reject: (err: Error) => void;
  timer: number;
}

interface SniffWaiter {
  resolve: (path: string) => void;
  reject: (err: Error) => void;
  timer: number;
  stopTimer: number;
}

/** r548：待抄正文的背压队列项——只存序号与 requestId（元数据），正文在
 * 泵到该项时才经 getResponseBody 取回，多 MB 字符串不在任何队列里堆积 */
interface BodyJob {
  idx: number;
  requestId: string;
  /** r602：登记时的导航代次（见 SniffSession.navGen）——重载/导航后
   * 旧代 requestId 在浏览器侧已失效，泵到时直接跳过、不发
   * getResponseBody（旧口径照发必回 No resource 并计 bodyFail） */
  gen: number;
}

/** r602：requestId 登记（分片序号 + 导航代次） */
interface RequestReg {
  idx: number;
  gen: number;
}

/** r602：清单 requestId 登记（清单地址 + 导航代次） */
interface PlaylistReg {
  url: string;
  gen: number;
}

/**
 * r553：序号认片签名——某个分片的已存地址解析出的「序号指纹」：
 * dir 为目录（路径去掉文件名、不含主机）；template 为「序号文本候
 * 选」（原文件名干或其 base64 解码文本）里把该分片序号的那段数字
 * 替换成 \u0001 后的整串。响应侧用同一套解析现算模板，模板与目录
 * 都对上才认——约束细节见 buildIndexClaimSigs 注（宁落选不误认）。
 */
interface IndexClaimSig {
  dir: string;
  template: string;
}

/** r553：文本里的一段极大数字串（digitRunsOf 的产出） */
interface DigitRun {
  start: number;
  len: number;
  value: number;
}

interface CtxInfo {
  id: number;
  origin: string;
  /** r528：该上下文所属 frame 的 id（executionContextCreated 的 auxData.frameId；
   * 取不到时为空串）——与 Network 事件的 frameId 关联，判定哪个 frame 在发分片 */
  frameId: string;
}

/**
 * r528：播放器候选——一个含 video 的执行上下文的发现快照。probe 时采集
 * 该帧内最佳 video（时长最长者）的状态并打分，discoverPlayer/复评/抓错
 * 切换共用同一份排序口径。
 */
interface PlayerCandidate {
  ctxId: number;
  origin: string;
  frameId: string;
  /** 该帧内 video 元素个数 */
  videoCount: number;
  /** 最佳 video 在帧内的序号（控制/心跳按此定位，单 video 帧恒 0） */
  videoIndex: number;
  /** 最佳 video 的 duration（秒，保留一位小数；未知/无元数据为 0） */
  duration: number;
  readyState: number;
  paused: boolean;
  bufferedNonEmpty: boolean;
  /** 该 frame 已发出与任务分片路径匹配的请求/响应（最强信号） */
  hasTraffic: boolean;
  score: number;
}

/** r527 诊断：捕获到的播放器请求头一条（保留原始大小写与出现顺序） */
interface DiagHeaderPair {
  name: string;
  value: string;
}

/**
 * r539：探针电池结论（直拉接管的判读凭据）。电池跑完时由 runDiagProbes
 * 填好存进会话与静态表，HlsDownloader 在批次边界凭它决定是否把剩余
 * 分片从旁听抄取切给直拉：p7Status 为 2xx → uTLS 路线（配方 = 捕获的
 * 播放器 UA/Referer + P0 存量 Cookie，与 P7 探针逐项同口径）；
 * p1Status 为 2xx → 原生路线（头表 = playerHeaders，即 P1 全量复刻表）。
 * 状态 0 = 该探针异常/未跑出状态码。结论只是「探针那一片、那一刻」
 * 的实测，接管后仍按死亡分级判读、失败退回旁听，不当定论写死。
 */
export interface DiagTakeoverVerdict {
  p1Status: number;
  p7Status: number;
  /** P1 全量复刻头表（原生接管路线逐字用它） */
  playerHeaders: Record<string, string>;
  /** P7 配方三件：播放器实际 UA / Referer / P0 存量 Cookie */
  utlsUa: string;
  utlsReferer: string;
  utlsCookie: string;
  /** 探针目标分片序号（判读用） */
  probeSegIndex: number;
  /** r564：播放器实际取片主机（探针目标 URL 的主机——探针目标本就是
   * 捕获到的播放器分片请求地址，P1/P7 的 200 正是打在这台主机上）；
   * 解析不出为空串。HlsDownloader 接管改打此主机（见 maybeStartTakeover） */
  playerHost: string;
  /** r564：清单首片主机（diagExpectHost）；与 playerHost 不同时接管
   * 分片 URL 改写到播放器主机（同路径同 query），相同/为空则不改写 */
  playlistHost: string;
}

/**
 * r546：会话等待快照（HlsDownloader 的漏接看门狗判读用）：会话还活着时
 * 「已覆盖的最大分片序号」与本会话新抄数——某片迟迟未到、而序号比它大
 * 的片已被抄到，即播放器已越过该片、不会再为它发请求（至少本轮扫掠
 * 内），是「漏接」区别于「还没轮到」的决定性信号。
 */
export interface SniffWaitSnapshot {
  maxCovered: number;
  captured: number;
  covered: number;
}

/** 一次旁听会话的全部状态（同一时刻只允许一个会话：页面里只有一个播放器） */
class SniffSession {
  taskId: string = '';
  dir: string = '';
  pageReferer: string = '';
  total: number = 0;
  /** r525：键 = 分片 URL 的 pathname+search（去主机名，CDN 主机名会轮换） */
  urlToIndex: Map<string, number> = new Map<string, number>();
  /** r546：抄取匹配的容错索引（精确键未命中时的认片兜底，全部要求键在
   * 清单内唯一——同键多片即视为歧义、不登记，宁漏勿错认）：去查询串的
   * pathname 键、兄弟键（祖父目录/文件名，去查询串）、文件名键。定案背
   * 景：2026-12-10 真机三进程同型——续传首片（第 854 片）的播放器请求
   * 路径落在期望目录内却精确未命中（清单登记地址与播放器实际请求在查
   * 询串/变体目录/文件名任一层有别），该片永不被认下、整批永不结算。 */
  pathOnlyToIndex: Map<string, number> = new Map<string, number>();
  siblingPathToIndex: Map<string, number> = new Map<string, number>();
  fileNameToIndex: Map<string, number> = new Map<string, number>();
  /** r546：经容错索引认下过的分片（认片日志每片至多一行） */
  fallbackNoted: Set<number> = new Set<number>();
  /** r547：每片当前登记的完整地址（建会话时 = 存量清单地址；会话内
   * 清单刷新命中后逐片更新为现行地址）——全部认片索引由本表重建，
   * 是会话内地址的唯一事实来源 */
  segUriByIndex: Map<number, string> = new Map<number, string>();
  /** r553：序号认片签名表（分片序号 → 该片全部签名候选；rebuildIndexes
   * 随其余认片索引一并重建），见 IndexClaimSig 注 */
  indexClaimByIndex: Map<number, IndexClaimSig[]> = new Map<number, IndexClaimSig[]>();
  /** r547：待取正文的清单响应（requestId → 清单地址）——媒体清单响应
   * 在 onResponseReceived 登记、onLoadingFinished 时取正文刷新地址表 */
  playlistReqs: Map<string, PlaylistReg> = new Map<string, PlaylistReg>();
  /** r602：导航代次——每次宿主重载/导航前 +1 并清 requestIndex/
   * playlistReqs/bodyJobs 里的旧代登记。重载后旧 requestId 的响应体
   * 已被浏览器回收，拿它发 getResponseBody 必回「No resource with
   * given identifier found」（2026-12-14 真机片 77/81/88 均在重载后
   * 中招），旧代登记一律静默跳过、不计失败。 */
  navGen: number = 0;
  /** r547：清单正文取用节流——同一时刻只取一份、两次取用至少间隔
   * PLAYLIST_FETCH_GAP_MS（播放器可能反复拉同一清单，刷新幂等） */
  playlistFetchBusy: boolean = false;
  lastPlaylistFetchAt: number = 0;
  /** r547：清单分片数不一致的日志已记条数（上限 3，防反复拉清单刷屏） */
  refreshMismatchLogs: number = 0;
  /** r547：扫掠当前目标序号（runSweep 每轮 seek 前更新；-1 = 尚无目标）
   * ——落选 200 响应的候选地址按它归属，拿不准时不记 */
  sweepTarget: number = -1;
  /** r547：已记过候选地址的分片（候选日志每片每会话至多一行） */
  candidateNoted: Set<number> = new Set<number>();
  /** r546：等待者登记时刻（分片序号 → 首个等待者登记的毫秒时刻）——
   * 心跳行带出「未结算缺片 + 最长已等时长」，同类卡滞日志自明 */
  waiterSince: Map<number, number> = new Map<number, number>();
  /** 每片在时间轴上的起始秒（跳播扫掠定位用） */
  cumStart: number[] = [];
  durations: number[] = [];
  /** 已覆盖（续传已下 + 本会话抄到）的分片序号 */
  covered: Set<number> = new Set<number>();
  preCovered: number = 0;
  /** 本会话新抄到的片数 */
  captured: number = 0;
  ended: boolean = false;
  endReason: string = '';
  fatalEnd: boolean = false;
  /** stopSession 已拆：迟到的响应体不再落盘 */
  tornDown: boolean = false;
  /** requestId → 分片序号（响应 2xx 已到、等 loadingFinished 抄体） */
  requestIndex: Map<string, RequestReg> = new Map<string, RequestReg>();
  /** r548：正文抄取的串行背压队列（见 BodyJob）——同一时刻只让一份正文
   * 在「取回 + worker 解码落盘」管线里，防多份多 MB 正文同刻压进
   * TaskPool 共享堆（2026-12-10 六次 OOM 崩溃的并发侧成因） */
  bodyJobs: BodyJob[] = [];
  bodyBusy: boolean = false;
  /** 已记过异常状态的分片（同一片只记一次，别刷屏） */
  anomalyLogged: Set<number> = new Set<number>();
  waiters: Map<number, SniffWaiter[]> = new Map<number, SniffWaiter[]>();
  matchedResponses: number = 0;
  bodyOk: number = 0;
  bodyFail: number = 0;
  firstBodyError: string = '';
  contexts: Map<number, CtxInfo> = new Map<number, CtxInfo>();
  runtimeOk: boolean = false;
  playerCtxId: number = -1;
  playerOrigin: string = '';
  controlReady: boolean = false;
  startedAt: number = 0;
  lastCaptureAt: number = 0;
  /** r518：本会话跑在根层常驻宿主里（会话结束时须置空宿主页释放播放器） */
  usesHost: boolean = false;
  /** r518：最近一片 getResponseBody 抄取耗时（宿主心跳判读用），-1 = 尚无 */
  lastCaptureMs: number = -1;
  heartbeatTimer: number = 0;
  /** r520 诊断：响应样本已记条数（上限 DIAG_SAMPLE_MAX） */
  diagSamples: number = 0;
  /** r520 诊断：全部 responseReceived 按 type 的累计计数（心跳带出） */
  diagTypeCounts: Map<string, number> = new Map<string, number>();
  /** r520 诊断：落选原因已记条数（上限 DIAG_REJECT_MAX，未匹配/已匹配落选共用） */
  diagRejects: number = 0;
  /** r520 诊断：最近 5 条响应摘要（type/status/短 URL），seek 无收获时回放 */
  diagRecent: string[] = [];
  /** r520 诊断：清单首片的主机名（落选原因的期望值） */
  diagExpectHost: string = '';
  /** r520 诊断：清单首片的路径目录前缀（落选原因的期望值） */
  diagExpectPathDir: string = '';
  /** r521：本会话是否走了 CDP 预挂载时序（enable 先于导航/重载） */
  preMounted: boolean = false;
  /** r521：扫掠解死结已用次数（重载宿主页逼已缓冲分片重发，上限 RELOAD_BREAK_MAX） */
  reloadBreaks: number = 0;
  /** r525：播放器主机名与清单不一致的提示行是否已记（每会话至多一行） */
  hostMismatchNoted: boolean = false;
  /** r527 诊断：第一个被匹配到的播放器分片请求的完整请求头（捕获后不再变） */
  diagPlayerHeaders: DiagHeaderPair[] | null = null;
  /** r527 诊断：上述播放器请求的完整 URL（与 diagPlayerHeaders 同刻捕获） */
  diagPlayerUrl: string = '';
  /** r527 诊断：分片序号 → 清单里的完整 URI（r529 起探针目标改用捕获到的
   * 播放器请求地址，本表只留作判读对照） */
  diagUriByIndex: Map<number, string> = new Map<number, string>();
  /** r529 诊断：兄弟变体索引——「祖父目录/文件名」→ 分片序号。仅供画像
   * 捕获在精确未命中时认播放器的异变体分片请求，抄取匹配不查此表 */
  diagSiblingIndex: Map<string, number> = new Map<string, number>();
  /** r527 诊断：P0 基线头（UA+Referer+Cookie，HlsDownloader 按现行会话头口径交来） */
  diagP0Headers: Record<string, string> = {};
  /** r527 诊断：探针电池是否已启动（每会话只跑一次） */
  diagProbesStarted: boolean = false;
  /** r539：探针电池结论（跑完才有；HlsDownloader 直拉接管的判读凭据） */
  diagVerdict: DiagTakeoverVerdict | null = null;
  /** r528：已发出过匹配分片请求/响应的 frameId 集合（候选打分的最强信号） */
  trafficFrames: Set<string> = new Set<string>();
  /** r531：已向清单主机发过任何请求的 frameId 集合（清单与分片同主机，
   * 清单请求先于分片出现）——等待就绪状态的退出信号与判读行用；与
   * trafficFrames 分开记，不参与 r528 打分 */
  playlistHostFrames: Set<string> = new Set<string>();
  /** r528：最近一次枚举出的候选表（按得分降序），选择/切换/复评共用 */
  candidates: PlayerCandidate[] = [];
  /** r528：当前选中候选在其帧内的 video 序号（控制/心跳/缓冲判定按此定位） */
  playerVideoIndex: number = 0;
  /** r528：当前候选被选中的时刻（抓错宽限的起算点） */
  candidateSelectedAt: number = 0;
  /** r528：选中当前候选那一刻的 matchedResponses（宽限内有无新匹配响应的对照） */
  candidateTrafficAtSelect: number = 0;
  /** r528：被判抓错过的上下文 id（降权；出现 duration/流量后可被复评赦免） */
  triedWrong: Set<number> = new Set<number>();
  /** r528：候选已轮完——抓错切换停用，扫掠回到既有三振计数 */
  candidatesExhausted: boolean = false;
  /** r528：上次复评时刻（首片之前按周期复评候选） */
  lastReevalAt: number = 0;
  /** r528：宿主页半载入（连接后重载未成）——发现宽限/复评/收尾窗口放宽 */
  halfLoaded: boolean = false;
  /** r528：最近一次枚举实际探测的 http 上下文数（未找到日志的判读用） */
  lastProbeCtxCount: number = 0;
}

export class CdpPassiveSniffer {
  private static readonly PORT: number = 9222;
  private static readonly CMD_TIMEOUT_MS: number = 15000;
  /** r606：CDP 命令超时分级——evaluate 是探针/心跳，6 秒未回即宿主
   * 繁忙或页面卡死，等满 15 秒只堵扫掠与心跳；getResponseBody 传
   * ~1MB 分片正文（base64 约 1.5MB），10 秒未回基本是正文泵被堵，
   * 早失败早让泵放行下一项（串行泵一堵全队正文过期级联超时，
   * 2026-12-14 11:03 实证 608/609/610/611 连环超时）。 */
  private static readonly CMD_TIMEOUT_EVAL_MS: number = 6000;
  private static readonly CMD_TIMEOUT_BODY_MS: number = 10000;
  /** r606：连续 CDP 超时熔断——满 3 次进 60 秒降级期：正文抄取
   * 跳过（不计 bodyFail、不判死，扫掠 re-seek 逼取或补片 fetch
   * 收口）、补片链直达 fetch；evaluate 仍放行作恢复探针，任一
   * 命令成功即清连败并提前解除降级。 */
  private static readonly CDP_TIMEOUT_STREAK_MAX: number = 3;
  private static readonly CDP_DEGRADED_MS: number = 60000;
  private static cdpTimeoutStreak: number = 0;
  private static cdpDegradedUntil: number = 0;

  /** r606：CDP 是否处于连续超时降级期（补片链据此跳级直达 fetch） */
  static isCdpDegraded(): boolean {
    return Date.now() < CdpPassiveSniffer.cdpDegradedUntil;
  }

  private static noteCdpTimeout(method: string): void {
    CdpPassiveSniffer.cdpTimeoutStreak++;
    if (CdpPassiveSniffer.cdpTimeoutStreak >= CdpPassiveSniffer.CDP_TIMEOUT_STREAK_MAX &&
      !CdpPassiveSniffer.isCdpDegraded()) {
      CdpPassiveSniffer.cdpDegradedUntil = Date.now() + CdpPassiveSniffer.CDP_DEGRADED_MS;
      logWarn(`旁听：CDP 连续超时 ${CdpPassiveSniffer.cdpTimeoutStreak} 次（最近 ${method}），` +
        `进入 ${CdpPassiveSniffer.CDP_DEGRADED_MS / 1000} 秒降级期：跳过正文抄取、补片直达 fetch，evaluate 探针恢复即解除`);
    }
  }

  private static noteCdpSuccess(): void {
    if (CdpPassiveSniffer.cdpTimeoutStreak > 0 || CdpPassiveSniffer.isCdpDegraded()) {
      if (CdpPassiveSniffer.isCdpDegraded()) {
        logInfo('旁听：CDP 命令恢复应答，提前解除超时降级期');
      }
      CdpPassiveSniffer.cdpTimeoutStreak = 0;
      CdpPassiveSniffer.cdpDegradedUntil = 0;
    }
  }
  /** 扫掠总时长上限：12 分钟。超了就如实收尾（缺片降级），不无限耗。 */
  private static readonly SESSION_MAX_MS: number = 12 * 60 * 1000;
  /** 每步跳播后等收获的上限 */
  private static readonly SEEK_WAIT_MS: number = 20000;
  /** 无控制权时多久没新分片就收尾 */
  private static readonly IDLE_GIVEUP_MS: number = 90000;
  /** r518：宿主心跳间隔——真机日志据此判读隐藏态下抄取节奏有没有塌 */
  private static readonly HEARTBEAT_MS: number = 20000;
  /** r520 诊断：响应样本行上限（前 30 条，含未匹配的） */
  private static readonly DIAG_SAMPLE_MAX: number = 30;
  /** r520 诊断：落选原因行上限（前 20 条） */
  private static readonly DIAG_REJECT_MAX: number = 20;
  /** r521：扫掠解死结（重载宿主页逼已缓冲分片重发）的会话级上限——超限后
   * 无收获回到原熔断计数，防页面真坏掉时无限重载空转 */
  private static readonly RELOAD_BREAK_MAX: number = 3;
  /** r528：抓错宽限——选中候选起播后此时长内 duration 仍为 0 且无任何
   * 匹配分片响应，判抓错换候选（不计三振） */
  private static readonly WRONG_TARGET_GRACE_MS: number = 15000;
  /** r528：半载入（halfLoaded）时抓错宽限放宽值 */
  private static readonly WRONG_TARGET_GRACE_HALF_MS: number = 45000;
  /** r528：首片之前复评候选的周期（与宿主心跳 20 秒同量级） */
  private static readonly REEVAL_MS: number = 5000;
  /** r528：半载入时复评周期放宽值 */
  private static readonly REEVAL_HALF_MS: number = 10000;
  /** r531：等待播放器就绪的上限——全部候选未就绪时先等它初始化，
   * 别在平局里抓错目标把会话耗死（r530 真机定性） */
  private static readonly WAIT_READY_MS: number = 45000;
  /** r600：等待期首次重载触发（无清单主机请求时）；半载入放宽 */
  private static readonly WAIT_RELOAD_AT_MS: number = 18000;
  private static readonly WAIT_RELOAD_AT_HALF_MS: number = 36000;
  /** r600：播放器上下文重探间隔/次数 */
  private static readonly PREPARE_RETRY_MS: number = 1200;
  private static readonly PREPARE_RETRY_MAX: number = 3;
  /** r531：半载入时等待就绪上限放宽值（150–180 秒量级取上限） */
  private static readonly WAIT_READY_HALF_MS: number = 90000;

  private static session: SniffSession | null = null;
  private static ws: webSocket.WebSocket | null = null;
  private static wsConnected: boolean = false;
  private static nextMsgId: number = 1;
  private static pendingCommands: Map<number, PendingCmd> = new Map<number, PendingCmd>();
  private static msgLogCount: number = 0;
  /** r539：探针结论静态表（任务 id → 结论）：会话收尾后仍可查——
   * HlsDownloader 在批次边界判读接管时，会话可能已被接管动作本身
   * 或异常收尾拆掉，结论不能只挂在会话对象上。 */
  private static verdicts: Map<string, DiagTakeoverVerdict> = new Map<string, DiagTakeoverVerdict>();
  /** r552：探针结论落账时刻（任务 id → 毫秒）：接管判死后只有比判死
   * 更晚落账的新结论才许复活接管（见 HlsDownloader.maybeStartTakeover）。 */
  private static verdictTimes: Map<string, number> = new Map<string, number>();
  /** r547：清单刷新后的现行地址静态表（任务 id → 序号 → 完整地址）：
   * 会话收尾后仍可查——HlsDownloader 的看门狗/补片链可能在会话已拆
   * 后才取地址（与 r539 结论表同款理由）。只收录经会话清单正文证实
   * 的刷新，不收录落选候选（候选另存下表）。 */
  private static liveAddresses: Map<string, Map<number, string>> = new Map<string, Map<number, string>>();
  /** r547：落选 200 候选地址静态表（任务 id → 序号 → 完整地址）：
   * 来历是播放器本人的 2xx 响应、但序号归属靠扫掠目标推定，未经清单
   * 证实——补抓时只许先试它、失败必须回现行/存量地址（见 HlsDownloader
   * fetchParkedSegment 的 r547 段）。 */
  private static candidateAddresses: Map<string, Map<number, string>> = new Map<string, Map<number, string>>();
  /** r547：清单正文两次取用的最小间隔（毫秒） */
  private static readonly PLAYLIST_FETCH_GAP_MS: number = 5000;
  /** r539：宿主目标 id 缓存——任一次成功锁定宿主目标（预挂载/旧序
   * connect）后记下其 CDP 目标 id（id 跨导航不变），后续预挂载凭 id
   * 直接认人，不再依赖 URL 标记/空白唯一性（见 preConnect 的 r539 段）。 */
  private static hostTargetId: string = '';

  /**
   * r539：取某任务最近一轮探针电池的结论（没有 = 电池还没跑完/没跑）。
   * HlsDownloader 直拉接管的唯一判读入口。
   */
  static takeoverVerdict(taskId: string): DiagTakeoverVerdict | null {
    const v: DiagTakeoverVerdict | undefined = CdpPassiveSniffer.verdicts.get(taskId);
    return v === undefined ? null : v;
  }

  /** r552：某任务探针结论的落账时刻（毫秒；从未落账回 0）。 */
  static verdictStoredAt(taskId: string): number {
    const t: number | undefined = CdpPassiveSniffer.verdictTimes.get(taskId);
    return t === undefined ? 0 : t;
  }

  /**
   * r707：把一份落盘恢复的探针配方 seed 进静态结论表——应用重启后内存
   * verdict 丢失，HlsDownloader 从旁路文件读回后经本方法注入，令批次边界
   * maybeStartTakeover 能像本轮刚跑完探针一样直接判读接管，跳过「独立 uTLS
   * 403 三连败 + 旁听重跑探针」整轮。落账时刻用当前时刻，确保判死复活对账
   *（r552）认它是新结论。仅 HlsDownloader 起步调用，正常探针落账仍走原路径。
   */
  static seedVerdict(taskId: string, verdict: DiagTakeoverVerdict): void {
    CdpPassiveSniffer.verdicts.set(taskId, verdict);
    CdpPassiveSniffer.verdictTimes.set(taskId, Date.now());
  }

  /**
   * r547：某片经会话内清单刷新证实的现行地址（无刷新记录返回 ''）。
   * HlsDownloader 看门狗/补片链取地址时先问这里，命中即弃存量地址。
   */
  static liveAddress(taskId: string, index: number): string {
    const perTask: Map<number, string> | undefined = CdpPassiveSniffer.liveAddresses.get(taskId);
    if (!perTask) {
      return '';
    }
    const uri: string | undefined = perTask.get(index);
    return uri === undefined ? '' : uri;
  }

  /**
   * r547：某片的落选 200 候选现行地址（无记录返回 ''）。未经清单证实，
   * 调用方只许先试、失败必须回现行/存量地址。
   */
  static candidateAddress(taskId: string, index: number): string {
    const perTask: Map<number, string> | undefined = CdpPassiveSniffer.candidateAddresses.get(taskId);
    if (!perTask) {
      return '';
    }
    const uri: string | undefined = perTask.get(index);
    return uri === undefined ? '' : uri;
  }

  /**
   * r546：会话等待快照（漏接看门狗用）。会话不存在/已收尾 → null；
   * 否则回已覆盖最大序号与本会话新抄数（判读口径见 SniffWaitSnapshot）。
   */
  static waitSnapshot(taskId: string): SniffWaitSnapshot | null {
    const s: SniffSession | null = CdpPassiveSniffer.session;
    if (!s || s.taskId !== taskId || s.ended) {
      return null;
    }
    let maxCovered: number = -1;
    s.covered.forEach((i: number) => {
      if (i > maxCovered) {
        maxCovered = i;
      }
    });
    return { maxCovered: maxCovered, captured: s.captured, covered: s.covered.size };
  }

  // ---------------- 对外接口（HlsDownloader 调用） ----------------

  /**
   * r519：是否有活着的旁听会话（宿主正被它占用）。清单宿主链据此让行——
   * 会话期间宿主页是播放器页，清单取流不许把宿主导航走。
   */
  static hasActiveSession(): boolean {
    const s: SniffSession | null = CdpPassiveSniffer.session;
    return s !== null && !s.ended;
  }

  /**
   * 建会话（已建则复用）。返回 '' 表示会话可用（或已在跑/已完整覆盖）；
   * 返回「旁听终止：…」= 本任务旁听判死（调用方打判死标记、本进程内不再试）；
   * 返回「旁听等待：…」= 暂时不可用、不是判死（会话被另一任务占用 / 应用在
   * 后台 / 宿主未挂载）——调用方本轮走兜底级，后续批次照常再试。
   * alreadyDone = 任务已落盘的分片数（续传跳过，不再扫它们）。
   * pageReferer = 任务的来源页 URL（r518 起同时是宿主的载入地址）。
   */
  /** r602：startSession 在途防重入——同任务并发调用共享同一次启动
   * （见 startSession 包装注）；不同任务的启动串行排队等前一次落定
   * 再判读（会话独占口径不变）。 */
  private static startInFlight: Promise<string> | null = null;
  private static startInFlightTask: string = '';

  /**
   * r602：会话启动去重（源头治理）——旧口径 4 路回落工人同秒各调一次
   * startSession：后台路径在会话赋值前先 await 宿主探针，4 路全穿过
   * 「已有会话」检查、各建一个会话对象互相覆盖、各开一条 CDP WS 并
   * 各 enable 一次 Network（2026-12-14 10:10:28 真机：会话启动×4、
   * CDP 已连接×4、Network.enable×4、每条响应事件被处理 4 遍）。
   * 修法：入口同步登记在途启动（首个 await 之前），同任务并发调用
   * 直接共享同一 Promise 的结果；异任务调用等在途启动落定后重新
   * 判读（届时已有会话检查/独占口径自然接住）。「会话启动」日志随
   * 真正执行的内层只打一次。
   */
  static async startSession(taskId: string, dir: string, infos: PassiveSegmentInfo[],
    alreadyDone: number, pageReferer: string,
    diagP0Headers?: Record<string, string>,
    missingIndices?: Set<number>): Promise<string> {
    const inFlight: Promise<string> | null = CdpPassiveSniffer.startInFlight;
    if (inFlight !== null) {
      if (CdpPassiveSniffer.startInFlightTask === taskId) {
        return await inFlight;
      }
      try {
        await inFlight;
      } catch (e) {
        // 前一次启动异常不阻塞本次判读（内层本就以字符串回错误）
      }
      return await CdpPassiveSniffer.startSession(taskId, dir, infos,
        alreadyDone, pageReferer, diagP0Headers, missingIndices);
    }
    const p: Promise<string> = CdpPassiveSniffer.startSessionInner(taskId, dir,
      infos, alreadyDone, pageReferer, diagP0Headers, missingIndices);
    CdpPassiveSniffer.startInFlight = p;
    CdpPassiveSniffer.startInFlightTask = taskId;
    try {
      return await p;
    } finally {
      if (CdpPassiveSniffer.startInFlight === p) {
        CdpPassiveSniffer.startInFlight = null;
        CdpPassiveSniffer.startInFlightTask = '';
      }
    }
  }

  private static async startSessionInner(taskId: string, dir: string,
    infos: PassiveSegmentInfo[],
    alreadyDone: number, pageReferer: string,
    diagP0Headers?: Record<string, string>,
    missingIndices?: Set<number>): Promise<string> {
    // r517：启动瞬间无条件留痕，先于一切早退出口——r516 真机日志旁听零命中，
    // 事后无从分辨「根本没被调用」与「调用了但静默失败」，这行就是为此而打。
    logInfo(`旁听：会话启动（任务 ${taskId}，共 ${infos.length} 片）`);
    const cur: SniffSession | null = CdpPassiveSniffer.session;
    // r549：调用方声明的缺片（挂起未落盘）不得被「已下计数」播种吞掉：
    // 暂存模式下已下计数不是严格前缀——内部缺口之后的片也计入已下数，
    // 按计数播 [0, alreadyDone) 会把缺口片一并标成已覆盖，waitSegment
    // 随即秒回一个从未落盘的临时文件路径，调用方 stat 不到、整级判死
    // （2026-12-10 尾段补片 1690 每轮 5–14ms 死于 Stat failed 实证）。
    // 已有会话先摘除缺片在播种段 [0, preCovered) 内的标记（本会话真抄
    // 到的片不在播种段、不动），新建会话播种时同样跳过缺片。
    if (cur && cur.taskId === taskId && missingIndices !== undefined) {
      missingIndices.forEach((idx: number) => {
        if (idx < cur.preCovered && cur.covered.has(idx)) {
          cur.covered.delete(idx);
          logInfo(`旁听：缺片 ${idx} 摘除已下计数播种标记（计数含缺口后分片，播种不等于已抄到）`);
        }
      });
    }
    if (cur && cur.taskId === taskId) {
      if (!cur.ended) {
        // r527 诊断：会话已在跑时补交 P0 基线（创建那次没带到的情况下）
        if (diagP0Headers && Object.keys(cur.diagP0Headers).length === 0) {
          cur.diagP0Headers = diagP0Headers;
        }
        return '';
      }
      if (cur.covered.size >= cur.total) {
        return '';
      }
      // r549：会话已收尾但声明缺片仍未覆盖——收尾时的「全部覆盖」是被
      // 计数播种误报的，不按「失败收尾不再重开」判死：落到下方作废旧
      // 会话、新建会话补抓。
      const gapRemains: boolean = missingIndices !== undefined &&
        Array.from(missingIndices).some((idx: number) => !cur.covered.has(idx));
      if (!gapRemains) {
        // 已以失败收尾的会话本轮不再重开（原因不会自愈：方法不支持/覆盖不全）
        return `旁听终止：${cur.endReason}`;
      }
      logInfo('旁听：已收尾会话仍有声明缺片未覆盖（计数播种误报全覆盖），作废旧会话重新建会话补抓');
    }
    // r518 会话独占：别的任务的会话还活着 → 不许互踩关闭（r517 真机双任务
    // 抢同一播放器：一会话被提前关掉、回退后又重启，互相干扰）。本轮返回
    // 「旁听等待」，调用方走兜底级，本任务后续批次还会再来试旁听。
    if (cur && !cur.ended) {
      logWarn(`旁听：会话独占——任务 ${cur.taskId} 的会话进行中，任务 ${taskId} 本轮先走兜底级`);
      return '旁听等待：另一任务的旁听会话进行中，本轮先走兜底级';
    }
    if (cur) {
      CdpPassiveSniffer.stopSession(cur.taskId);
    }
    // r518：宿主是根层常驻 Web，浏览器页在不在与旁听无关（r517 时代的
    // 「浏览器页面不在，无从旁听」判死自此作废）。
    // r556：r518 那句「应用切后台时全部 Web 组件被分离」是未经实测的
    // 推定，本版正式推翻——后台时先探针（CDP 目标列表里宿主目标在场
    // 即活，根层常驻承载 + 切后台 onActive 再激活后通常在场，r561），不
    // 在场先自愈（SniffHost.reactivate 再激活后复探一次），两探皆空
    // 才回旧口径的「旁听等待」让调用方降级/挂起，不判死。
    if (!WebViewFetcher.isAppForeground()) {
      const alive: boolean = await CdpPassiveSniffer.probeHostAlive();
      if (alive) {
        logInfo('旁听：应用在后台，宿主目标探针在场，后台照常建会话（r556）');
      } else {
        logWarn('旁听：应用在后台且宿主目标不在场，尝试自动重挂（onActive 再激活后复探）');
        SniffHost.reactivate();
        const healed: boolean = await CdpPassiveSniffer.probeHostAlive();
        if (!healed) {
          return '旁听等待：应用在后台，宿主 Web 已分离（探针不在场、自动重挂未成）';
        }
        logInfo('旁听：宿主自动重挂成功（探针复在场），后台照常建会话');
      }
    }
    if (!SniffHost.hasController()) {
      return '旁听等待：宿主 Web 尚未挂载';
    }
    const s: SniffSession = new SniffSession();
    s.taskId = taskId;
    s.dir = dir;
    s.pageReferer = pageReferer;
    s.total = infos.length;
    let acc: number = 0;
    for (const info of infos) {
      // r547：地址先全量登记进 segUriByIndex，全部认片索引由
      // rebuildIndexes 从该表单一派生——建会话与会话内清单刷新（地址
      // 逐片更新后整表重建）共用同一口径，不会出现两处建表规则漂移
      s.segUriByIndex.set(info.index, info.uri);
      s.cumStart[info.index] = acc;
      s.durations[info.index] = info.duration;
      acc += info.duration;
    }
    CdpPassiveSniffer.rebuildIndexes(s);
    // r520 诊断：从首片 URI 拆出期望主机名与路径目录，作落选原因的对照值（只读）
    if (infos.length > 0) {
      const firstUri: string = infos[0].uri;
      const hostMatch: RegExpExecArray | null = /^https?:\/\/([^\/]+)/.exec(firstUri);
      if (hostMatch) {
        s.diagExpectHost = hostMatch[1];
      }
      const pathStart: number = firstUri.indexOf('/', firstUri.indexOf('://') + 3);
      if (pathStart >= 0) {
        const pathPart: string = firstUri.substring(pathStart);
        const lastSlash: number = pathPart.lastIndexOf('/');
        if (lastSlash > 0) {
          s.diagExpectPathDir = pathPart.substring(0, lastSlash + 1);
        }
      }
    }
    const pre: number = Math.max(0, Math.min(alreadyDone, s.total));
    for (let i: number = 0; i < pre; i++) {
      // r549：声明缺片不播种（理由见 startSession 头部摘除注释）——扫掠
      // 须以它为真实目标，玩家供片才抄得到。
      if (missingIndices !== undefined && missingIndices.has(i)) {
        continue;
      }
      s.covered.add(i);
    }
    s.preCovered = pre;
    s.startedAt = Date.now();
    s.lastCaptureAt = Date.now();
    s.usesHost = true;
    CdpPassiveSniffer.session = s;
    // r527 诊断：存下调用方交来的 P0 基线头（r529 起探针电池在画像捕获时取用）
    if (diagP0Headers) {
      s.diagP0Headers = diagP0Headers;
    }
    logInfo(`旁听：会话开始（任务 ${taskId}，共 ${s.total} 片，续传已下 ${pre} 片跳过，宿主模式）`);
    // r521：时序改预挂载——先认出宿主目标连上 CDP 并完成 enable，然后才让
    // 宿主导航/重载来源页，播放器从第一条请求起就在监听内（r519/r520 定性：
    // 第 0 片是载页流量，旧序「先载页后 enable」能不能抄到全靠竞速）。
    // 预挂载认不出目标（空白目标不唯一等）时退回旧序，但连接后补一次重载，
    // 把载页期已发出的首批请求逼出来在 enable 之后重发，盲区同样消灭。
    const preErr: string = await CdpPassiveSniffer.preConnect(s);
    if (preErr.length === 0) {
      s.preMounted = true;
      let navOk: boolean;
      CdpPassiveSniffer.bumpNavGen(s);
      if (SniffHost.isOnPage(pageReferer)) {
        logInfo('旁听：宿主已在来源页，enable 后重载来源页逼出首批请求');
        navOk = await SniffHost.reloadPage(pageReferer);
      } else {
        logInfo('旁听：enable 完成 → 开始载入来源页');
        navOk = await SniffHost.loadPage(pageReferer);
      }
      if (s.ended) {
        // 导航期间连接断开等已由 endSession 收尾（原因在会话结论行里）
        return `旁听终止：${s.endReason}`;
      }
      if (!navOk) {
        CdpPassiveSniffer.endSession(s, '宿主页面加载失败', true);
        return '旁听终止：宿主页面加载失败';
      }
    } else {
      logWarn(`旁听：预挂载未成（${preErr}），退回旧序：先载页再连接，连接后重载补盲区`);
      // 先拍宿主导航前的 CDP 目标快照（id → url），载入后连同 URL 片段标记
      // 一起锁定宿主目标，绝不误连用户的浏览器页（两边可能同开一个 123av 页）。
      const beforeUrls: Map<string, string> = await CdpPassiveSniffer.snapshotTargetUrls();
      CdpPassiveSniffer.bumpNavGen(s);
      const loaded: boolean = await SniffHost.loadPage(pageReferer);
      if (!loaded) {
        CdpPassiveSniffer.endSession(s, '宿主页面加载失败', true);
        return '旁听终止：宿主页面加载失败';
      }
      const connErr: string = await CdpPassiveSniffer.connect(s, pageReferer, beforeUrls);
      if (connErr.length > 0) {
        CdpPassiveSniffer.endSession(s, connErr, true);
        return `旁听终止：${connErr}`;
      }
      CdpPassiveSniffer.bumpNavGen(s);
      const reOk: boolean = await SniffHost.reloadPage(pageReferer);
      if (s.ended) {
        return `旁听终止：${s.endReason}`;
      }
      if (reOk) {
        logInfo('旁听：连接后已重载来源页（旧序盲区补救，首批请求将在 enable 后重发）');
      } else {
        // r528：页面只半载入（重载 25 秒超时）——播放器可能晚熟，发现
        // 宽限/复评/收尾窗口全线放宽，别按正常节奏把会话三振掉
        s.halfLoaded = true;
        logWarn('旁听：连接后重载来源页失败，继续会话（扫掠解死结仍可逼出请求）');
        logWarn(`旁听：宿主页半载入，播放器发现进入放宽模式（抓错宽限 ${Math.round(CdpPassiveSniffer.WRONG_TARGET_GRACE_HALF_MS / 1000)} 秒、复评 ${Math.round(CdpPassiveSniffer.REEVAL_HALF_MS / 1000)} 秒一轮）`);
      }
    }
    // r522：会话已建立——申请后台保活（AVSession + AUDIO_PLAYBACK 长时
    // 任务），让应用切后台/锁屏后播放器不被系统暂停。fire-and-forget：
    // 申请失败只降级（前台可下、后台暂停），绝不拖住或拖垮会话本身；
    // 释放走 endSession 统一出口成对处理。
    SniffBackgroundKeepAlive.acquire();
    CdpPassiveSniffer.startHeartbeat(s);
    // 扫掠循环异步跑（播放器控制 + 跳播逼取），waitSegment 只管等文件。
    CdpPassiveSniffer.runSweep(s).catch((e: Error) => {
      logWarn(`旁听：扫掠循环异常: ${e.message}`);
      CdpPassiveSniffer.endSession(s, `扫掠循环异常：${e.message}`, true);
    });
    return '';
  }

  /**
   * 等第 index 片被抄到落盘，兑现临时文件路径。会话已失败收尾且该片没抄到
   * → 以「旁听终止：…」开头拒绝（调用方据此判死本级）；超时/被暂停取消
   * 打断 → 普通错误拒绝（会话本身还活着，后续批次可再等）。
   */
  static waitSegment(taskId: string, index: number, timeoutMs: number,
    shouldStop: () => boolean): Promise<string> {
    return new Promise<string>((resolve: (path: string) => void,
      reject: (err: Error) => void) => {
      const s: SniffSession | null = CdpPassiveSniffer.session;
      if (!s || s.taskId !== taskId) {
        reject(new Error('旁听：会话不存在'));
        return;
      }
      if (s.covered.has(index)) {
        // r549：covered 混有「已下计数播种」的片——播种只表示主流程的
        // 计数声称下过，本会话从未抄到、临时文件根本不存在。直接兑现
        // 路径会让调用方 stat 一个不存在的文件、整级判死（尾段补片
        // 1690 实证）。先核落盘：文件在才兑现；不在 = 尚未抄到，摘除
        // 标记、落到下方按正常等片登记（扫掠会重新以它为目标）。
        const seededPath: string = CdpPassiveSniffer.tmpPathFor(s, index);
        let landed: boolean = false;
        try {
          landed = fs.accessSync(seededPath);
        } catch (e) {
          landed = false;
        }
        if (landed) {
          resolve(seededPath);
          return;
        }
        s.covered.delete(index);
        logInfo(`旁听：分片 ${index} 标记已覆盖但正文未落盘（计数播种误报），摘除标记转正常等片`);
      }
      if (s.ended) {
        reject(new Error(s.fatalEnd ? `旁听终止：${s.endReason}` : `旁听：${s.endReason}`));
        return;
      }
      const waiter: SniffWaiter = { resolve, reject, timer: 0, stopTimer: 0 };
      waiter.timer = setTimeout(() => {
        CdpPassiveSniffer.removeWaiter(s, index, waiter);
        reject(new Error(`旁听：等待第 ${index} 片超时（${Math.round(timeoutMs / 1000)} 秒）`));
      }, timeoutMs);
      waiter.stopTimer = setInterval(() => {
        if (shouldStop()) {
          CdpPassiveSniffer.removeWaiter(s, index, waiter);
          reject(new Error('旁听：等待被暂停/取消打断'));
        }
      }, 1000);
      let list: SniffWaiter[] | undefined = s.waiters.get(index);
      if (!list) {
        list = [];
        s.waiters.set(index, list);
      }
      list.push(waiter);
      // r546：记等待起点（心跳带出未结算缺片与最长已等时长）
      if (!s.waiterSince.has(index)) {
        s.waiterSince.set(index, Date.now());
      }
    });
  }

  /**
   * r549：摘除某片的已覆盖标记——调用方拿到 waitSegment 兑现的路径后
   * 发现正文文件并不存在时用（标记与落盘脱钩的兜底自愈），摘除后扫掠
   * 与等片都按未抄到处理。会话不匹配时静默跳过。
   */
  static uncoverIndex(taskId: string, index: number): void {
    const s: SniffSession | null = CdpPassiveSniffer.session;
    if (s !== null && s.taskId === taskId) {
      s.covered.delete(index);
    }
  }

  /**
   * r605：只查不等的池内副本——某片是否已被本会话抄到且正文真落盘
   * （covered 标记 + 临时文件存在且非空），是则回临时文件路径、否则 ''。
   * 批次结算转挂起前与补片泵真抓前先问这里：2026-12-14 10:51 实证，
   * 分片 588/590 的兜底工人先以 WEBVIEW_DETACHED 结算错误、旁听扫掠
   * 随后已把两片抄进池，批结算仍按旧错误把它们误挂起，补片泵再以
   * 4~5ms「秒补」空转一轮。计数播种的假 covered（文件不在）回 ''，
   * 与 waitSegment 的落盘核查同口径；本方法不摘标记、不删文件，
   * 消费方读走后自行 unlink（与 waitSegment 兑现路径的消费口径一致）。
   */
  static peekCopiedPath(taskId: string, index: number): string {
    const s: SniffSession | null = CdpPassiveSniffer.session;
    if (!s || s.taskId !== taskId || !s.covered.has(index)) {
      return '';
    }
    const path: string = CdpPassiveSniffer.tmpPathFor(s, index);
    try {
      return fs.statSync(path).size > 0 ? path : '';
    } catch (e) {
      return '';
    }
  }

  /** 任务一轮结束（完成/暂停/取消/失败）时调：拆会话、清未消费的抄取文件。 */
  static stopSession(taskId: string): void {
    const s: SniffSession | null = CdpPassiveSniffer.session;
    if (!s || s.taskId !== taskId) {
      return;
    }
    s.tornDown = true;
    if (!s.ended) {
      CdpPassiveSniffer.endSession(s, '任务结束，会话关闭', false);
    }
    // 没被消费的抄取文件清掉（下轮重抄）；已被调用方读走的早已 unlink，这里失败即不存在
    for (let i: number = s.preCovered; i < s.total; i++) {
      if (s.covered.has(i)) {
        try {
          fs.unlinkSync(CdpPassiveSniffer.tmpPathFor(s, i));
        } catch (e) {
          // 不存在/删不掉都不阻塞
        }
      }
    }
    CdpPassiveSniffer.session = null;
  }

  /**
   * r602：导航/重载前推进代次并清旧代登记——requestIndex/playlistReqs
   * 整表清（表内全是旧页请求），bodyJobs 里的旧代排队项丢弃（其
   * requestId 已失效、发 getResponseBody 必回 No resource）；在途
   * bodyBusy 项由泵的代次检查与 onBodyFail 的 No-resource 跳过兜底。
   * 调用点：startSession 的导航/重载、tryReloadBreak、等待期重载——
   * 一律在 reloadPage/loadPage 之前调（同 r525 清理前置口径）。
   */
  private static bumpNavGen(s: SniffSession): void {
    s.navGen++;
    const droppedJobs: number = s.bodyJobs.length;
    s.requestIndex.clear();
    s.playlistReqs.clear();
    s.bodyJobs.length = 0;
    if (droppedJobs > 0) {
      logInfo(`旁听：导航代次推进（第 ${s.navGen} 代），丢弃 ${droppedJobs} 个旧代待抄正文登记`);
    }
  }

  private static tmpPathFor(s: SniffSession, index: number): string {
    return `${s.dir}/.hls_sniff_${s.taskId}_${index}.tmp`;
  }

  private static removeWaiter(s: SniffSession, index: number, waiter: SniffWaiter): void {
    const list: SniffWaiter[] | undefined = s.waiters.get(index);
    if (list) {
      const at: number = list.indexOf(waiter);
      if (at >= 0) {
        list.splice(at, 1);
      }
      if (list.length === 0) {
        s.waiters.delete(index);
        // r546：waiterSince 不在此清——切片等待（HlsDownloader 看门狗）
        // 超时后会重登记等待者，起点须保留首次登记时刻，心跳的「最长
        // 已等」才真实；兑现（settleWaiters）时才清。残留条目只被心跳
        // 按现存等待者索引读取，不会误报。
      }
    }
    clearTimeout(waiter.timer);
    clearInterval(waiter.stopTimer);
  }

  private static settleWaiters(s: SniffSession, index: number, err: Error | null): void {
    const list: SniffWaiter[] | undefined = s.waiters.get(index);
    if (!list) {
      return;
    }
    s.waiters.delete(index);
    s.waiterSince.delete(index);
    for (const w of list) {
      clearTimeout(w.timer);
      clearInterval(w.stopTimer);
      if (err) {
        w.reject(err);
      } else {
        w.resolve(CdpPassiveSniffer.tmpPathFor(s, index));
      }
    }
  }

  /** 会话收尾：记结论行、拒掉没等到的等待者、关连接。文件不删（还要被消费）。 */
  private static endSession(s: SniffSession, reason: string, fatal: boolean): void {
    if (s.ended) {
      return;
    }
    s.ended = true;
    s.endReason = reason;
    s.fatalEnd = fatal;
    const missing: number = s.total - s.covered.size;
    const line: string = `旁听完成 ${s.covered.size}/${s.total} 片（本会话新抄 ${s.captured} 片` +
      `${missing > 0 ? `，缺 ${missing} 片` : ''}）：${reason}`;
    if (missing > 0) {
      logWarn(line);
    } else {
      logInfo(line);
    }
    const err: Error = new Error(fatal ? `旁听终止：${reason}` : `旁听：${reason}`);
    s.waiters.forEach((list: SniffWaiter[], index: number) => {
      if (s.covered.has(index)) {
        CdpPassiveSniffer.settleWaiters(s, index, null);
      } else {
        CdpPassiveSniffer.settleWaiters(s, index, err);
      }
    });
    // r518：会话收尾的统一出口——停心跳、释放宿主（置空页停播放器），
    // 完成/暂停/取消/删除/判死/连接断开都从这里过，不许留后台偷播的播放器。
    CdpPassiveSniffer.stopHeartbeat(s);
    if (s.usesHost) {
      SniffHost.blank(`会话结束：${reason}`);
    }
    // r522：后台保活成对释放（没申请过时是空操作）——不许长时占用
    // AVSession 与 AUDIO_PLAYBACK 长时任务。
    SniffBackgroundKeepAlive.release();
    CdpPassiveSniffer.closeWs();
  }

  // ---------------- r518 宿主心跳 ----------------

  /**
   * 宿主会话期间每 20 秒一行心跳：已抄数、最近一片抄取耗时、距上次抄取
   * 秒数、播放器 currentTime/暂停态。判读口径：用户切到首页后，若心跳里
   * 覆盖持续增长、播放器时间持续前进、单片耗时与浏览器页时代同量级
   * （r517 约 1–3 秒/片），则隐藏态未节流；若播放器 paused 或时间冻结、
   * 距上次抄取秒数持续变大，则是 ArkWeb 对隐藏 Web 的节流实锤。
   */
  private static startHeartbeat(s: SniffSession): void {
    CdpPassiveSniffer.stopHeartbeat(s);
    s.heartbeatTimer = setInterval(() => {
      if (!CdpPassiveSniffer.alive(s)) {
        CdpPassiveSniffer.stopHeartbeat(s);
        return;
      }
      CdpPassiveSniffer.heartbeatTick(s).catch((e: Error) => {
        // 心跳只是观测，失败不影响会话
      });
    }, CdpPassiveSniffer.HEARTBEAT_MS);
  }

  private static stopHeartbeat(s: SniffSession): void {
    if (s.heartbeatTimer !== 0) {
      clearInterval(s.heartbeatTimer);
      s.heartbeatTimer = 0;
    }
  }

  private static async heartbeatTick(s: SniffSession): Promise<void> {
    const idleSec: number = Math.round((Date.now() - s.lastCaptureAt) / 1000);
    const lastMs: string = s.lastCaptureMs >= 0 ? `${s.lastCaptureMs}ms` : '尚无';
    let player: string = '无控制权';
    if (s.controlReady && s.playerCtxId >= 0) {
      // r520 诊断增补：readyState/networkState/buffered 区间/页面可见性一并带出
      // r528：读的是选中候选在其帧内的那个 video（序号由发现阶段定）
      const expr: string = '(function(){try{var vs=document.querySelectorAll(\'video\');' +
        `var v=vs[${s.playerVideoIndex}]||vs[0];` +
        'if(!v){return \'novid\';}var bs=[];try{var b=v.buffered;' +
        'for(var i=0;i<b.length;i++){bs.push(Math.round(b.start(i))+\'-\'+Math.round(b.end(i)));}}catch(e){}' +
        'return \'t=\'+Math.round(v.currentTime)+\' \'+' +
        '(v.paused?\'paused\':\'playing\')+\' rate=\'+v.playbackRate+' +
        '\' rs=\'+v.readyState+\' ns=\'+v.networkState+\' buf=[\'+bs.join(\',\')+\'] vis=\'+document.visibilityState;' +
        '}catch(e){return \'err:\'+e.message;}})()';
      try {
        player = await CdpPassiveSniffer.evaluateIn(s.playerCtxId, expr);
      } catch (e) {
        player = '状态读取失败';
      }
    }
    if (!CdpPassiveSniffer.alive(s)) {
      return;
    }
    // r520 诊断：样本期之后只累计的各 type 响应计数随心跳带出
    let counts: string = '无';
    if (s.diagTypeCounts.size > 0) {
      const parts: string[] = [];
      s.diagTypeCounts.forEach((n: number, t: string) => {
        parts.push(`${t}:${n}`);
      });
      counts = parts.join(' ');
    }
    // r546：未结算缺片（有等待者未兑现的分片 = 下载侧当前批次卡住的片）
    // 与最长已等时长随心跳带出——「抄了不结算」型卡滞一眼自明，不必再
    // 靠多次重启的日志拼图
    let pending: string = '';
    if (s.waiters.size > 0) {
      const idxs: number[] = [];
      let longestSec: number = 0;
      const nowMs: number = Date.now();
      s.waiters.forEach((list: SniffWaiter[], idx: number) => {
        idxs.push(idx);
        const since: number | undefined = s.waiterSince.get(idx);
        if (since !== undefined) {
          const w: number = Math.round((nowMs - since) / 1000);
          if (w > longestSec) {
            longestSec = w;
          }
        }
      });
      idxs.sort((a: number, b: number) => a - b);
      const shown: string = idxs.length > 8 ?
        `${idxs.slice(0, 8).join(',')}…共${idxs.length}片` : idxs.join(',');
      pending = `，未结算缺片 ${shown}（最长已等 ${longestSec}s）`;
    }
    logInfo(`旁听：宿主心跳 已抄 ${s.covered.size}/${s.total}，最近一片 ${lastMs}，距上次抄取 ${idleSec}s，播放器 ${player}，响应计数 ${counts}${pending}`);
  }

  private static closeWs(): void {
    const ws: webSocket.WebSocket | null = CdpPassiveSniffer.ws;
    CdpPassiveSniffer.ws = null;
    CdpPassiveSniffer.wsConnected = false;
    CdpPassiveSniffer.pendingCommands.forEach((cmd: PendingCmd, id: number) => {
      CdpPassiveSniffer.pendingCommands.delete(id);
      clearTimeout(cmd.timer);
      cmd.reject(new Error('旁听：CDP 连接已关闭'));
    });
    if (ws) {
      try {
        ws.close();
      } catch (e) {
        // 关不掉也无妨（进程级连接）
      }
    }
  }

  private static alive(s: SniffSession): boolean {
    return CdpPassiveSniffer.session === s && !s.ended && !s.tornDown;
  }

  private static sleepMs(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      setTimeout(resolve, ms);
    });
  }

  // ---------------- CDP 连接（与 CdpFetcher 同口径的独立第二连接） ----------------

  /** 宿主导航前拍一张 CDP 目标快照（id → url），供载入后认目标。失败返回空表。 */
  private static async snapshotTargetUrls(): Promise<Map<string, string>> {
    const map: Map<string, string> = new Map<string, string>();
    try {
      const targets: CdpTargetInfo[] = await CdpPassiveSniffer.listTargets();
      for (const t of targets) {
        if (t.id.length > 0) {
          map.set(t.id, t.url);
        }
      }
    } catch (e) {
      // 快照失败不阻塞：URL 片段标记规则仍可锁定宿主目标
    }
    return map;
  }

  /** 连上宿主目标页并开 Network 域。返回 '' 或失败原因（原文判读）。 */
  private static async connect(s: SniffSession, referer: string,
    beforeUrls: Map<string, string>): Promise<string> {
    try {
      const targets: CdpTargetInfo[] = await CdpPassiveSniffer.listTargets();
      logInfo(`旁听：CDP 目标列表 ${targets.length} 个页面`);
      const target: CdpTargetInfo | null = CdpPassiveSniffer.pickHostTarget(targets, referer, beforeUrls);
      if (!target) {
        return 'CDP 没有可用的页面目标';
      }
      // r539：锁定成功即回填宿主目标 id 缓存，供后续会话预挂载凭 id 认人
      if (target.id.length > 0) {
        CdpPassiveSniffer.hostTargetId = target.id;
      }
      return await CdpPassiveSniffer.openWsAndEnable(s, target);
    } catch (e) {
      return `CDP 连接失败: ${(e as Error).message}`;
    }
  }

  /**
   * r521：CDP 预挂载——宿主还没导航到来源页时，先认出宿主目标连上并完成
   * enable，startSession 随后才让宿主导航/重载来源页，播放器的首批请求
   * 全部落在监听内（目标 id 跨导航不变、域开关跨文档有效，与旧序连接后
   * 目标不变是同一事实）。认目标两条（命中记日志）：①URL 带片段标记
   * #odh518（宿主还停在带标记的页面上时）；②目标列表里唯一的
   * about:blank（宿主被置空/刚启动时——浏览器页与取流 Web 都不在空白页
   * 时才唯一；不唯一就不认、退回旧序，绝不赌错目标）。返回 '' = 已连上
   * 并 enable；其余 = 未成原因（调用方走旧序兜底，不是判死）。
   *
   * r539：认目标补两条确定性路径（旧两条在真机恒败：会话收尾 blank()
   * 把宿主置成纯 about:blank、标记即丢；取流 Web 同样停在空白页，
   * 「唯一空白」恒不成立——2026-12-10 00:04 真机即此形）。新顺序：
   * ①②旧规则 → ③目标 id 缓存（任一次锁定成功后记下 id，id 跨导航
   * 不变，凭 id + URL 合理性校验直接认）→ ④身份握手（把闲置宿主拨到
   * 带标记的空白页再轮询目标列表，标记出现即认）。宿主静息页自 r539
   * 起恒带标记（组件初始页与 blank() 落点都改成 about:blank#odh518），
   * ③④是标记万一没出现在目标 URL 里时的双保险；全不中才退回旧序，
   * 行为不劣于从前，且每步都留日志供真机判读。
   */
  private static async preConnect(s: SniffSession): Promise<string> {
    try {
      let targets: CdpTargetInfo[] = await CdpPassiveSniffer.listTargets();
      let target: CdpTargetInfo | null = CdpPassiveSniffer.pickPreNavTarget(targets);
      if (!target) {
        target = CdpPassiveSniffer.pickByCachedId(targets);
      }
      if (!target) {
        // 身份握手：拨宿主到带标记空白页，轮询等标记出现在目标列表里
        await SniffHost.pokeIdentityMark();
        for (let round: number = 0; round < 8 && !target; round++) {
          await CdpPassiveSniffer.sleepMs(250);
          targets = await CdpPassiveSniffer.listTargets();
          target = CdpPassiveSniffer.pickPreNavTarget(targets);
          if (!target) {
            target = CdpPassiveSniffer.pickByCachedId(targets);
          }
        }
        if (target) {
          logInfo('旁听：预挂载认出宿主目标（规则：身份握手后标记/缓存命中）');
        }
      }
      if (!target) {
        return '未认出宿主目标（无标记目标且空白目标不唯一）';
      }
      if (target.id.length > 0) {
        CdpPassiveSniffer.hostTargetId = target.id;
      }
      const err: string = await CdpPassiveSniffer.openWsAndEnable(s, target);
      if (err.length > 0) {
        // 半途失败可能已开了一条 WS：先关掉，别让旧序重连后两条连接互踩
        //（旧连接的 onWsDead 迟到触发会误杀新会话）
        CdpPassiveSniffer.closeWs();
        return err;
      }
      logInfo('旁听：CDP 预挂载完成（Network/Runtime 已 enable，来源页尚未载入）');
      return '';
    } catch (e) {
      return `预挂载失败: ${(e as Error).message}`;
    }
  }

  /**
   * r539：凭 id 缓存认宿主目标——缓存 id 命中的目标还须通过 URL 合理性
   * 校验（带标记 / 空白页 / 与宿主当前页去片段后相同，三者居一），防 id
   * 被引擎回收复用到别家页面时误连。命中记一行日志。
   */
  private static pickByCachedId(targets: CdpTargetInfo[]): CdpTargetInfo | null {
    const cachedId: string = CdpPassiveSniffer.hostTargetId;
    if (cachedId.length === 0) {
      return null;
    }
    for (let i: number = 0; i < targets.length; i++) {
      if (targets[i].id !== cachedId) {
        continue;
      }
      const url: string = targets[i].url;
      if (url.indexOf(SniffHost.URL_MARK) >= 0 || url === 'about:blank') {
        logInfo('旁听：预挂载认出宿主目标（规则：目标 id 缓存）');
        return targets[i];
      }
      const cur: string = SniffHost.currentUrl();
      if (cur.length > 0) {
        const fragAt: number = url.indexOf('#');
        const bare: string = fragAt >= 0 ? url.substring(0, fragAt) : url;
        const curFragAt: number = cur.indexOf('#');
        const curBare: string = curFragAt >= 0 ? cur.substring(0, curFragAt) : cur;
        if (bare === curBare) {
          logInfo('旁听：预挂载认出宿主目标（规则：目标 id 缓存）');
          return targets[i];
        }
      }
      return null;
    }
    return null;
  }

  private static pickPreNavTarget(targets: CdpTargetInfo[]): CdpTargetInfo | null {
    for (let i: number = 0; i < targets.length; i++) {
      if (targets[i].url.indexOf(SniffHost.URL_MARK) >= 0) {
        logInfo('旁听：预挂载认出宿主目标（规则：URL 片段标记）');
        return targets[i];
      }
    }
    let blank: CdpTargetInfo | null = null;
    let blankCount: number = 0;
    for (let i: number = 0; i < targets.length; i++) {
      if (targets[i].url === 'about:blank') {
        blank = targets[i];
        blankCount++;
      }
    }
    if (blankCount === 1) {
      logInfo('旁听：预挂载认出宿主目标（规则：唯一空白目标）');
      return blank;
    }
    return null;
  }

  /** 打开到指定目标的 WS 并 enable Network/Runtime。返回 '' 或失败原因。 */
  private static async openWsAndEnable(s: SniffSession, target: CdpTargetInfo): Promise<string> {
    try {
      // r602：开新连接前先关旧连接——同一时刻只许一条 CDP WS 在场
      // （旧口径多条并存时每条响应事件被重复处理、Network.enable
      // 重复发）。旧连接的迟到 close/error/message 由下方身份守卫
      // 挡下，不误杀新会话。
      if (CdpPassiveSniffer.ws !== null) {
        CdpPassiveSniffer.closeWs();
      }
      const ws: webSocket.WebSocket = webSocket.createWebSocket();
      ws.on('message', (err: BusinessError, data: string | ArrayBuffer) => {
        if (CdpPassiveSniffer.ws !== ws) {
          return;
        }
        let text: string = '';
        if (typeof data === 'string') {
          text = data;
        } else if (data instanceof ArrayBuffer) {
          text = new util.TextDecoder().decodeToString(new Uint8Array(data));
        } else {
          const maybe: string = String(err);
          if (maybe.length > 0 && maybe.charAt(0) === '{') {
            text = maybe;
          }
        }
        if (text.length > 0) {
          CdpPassiveSniffer.onWsMessage(text);
        }
      });
      ws.on('close', () => {
        if (CdpPassiveSniffer.ws === ws) {
          CdpPassiveSniffer.onWsDead(new Error('旁听：CDP 连接已断开'));
        }
      });
      ws.on('error', () => {
        if (CdpPassiveSniffer.ws === ws) {
          CdpPassiveSniffer.onWsDead(new Error('旁听：CDP 连接出错'));
        }
      });
      const openPromise: Promise<boolean> = new Promise<boolean>((resolve: (v: boolean) => void) => {
        ws.on('open', () => {
          resolve(true);
        });
        setTimeout(() => {
          resolve(false);
        }, 10000);
      });
      const connected: boolean = await ws.connect(target.wsUrl);
      if (!connected) {
        return 'CDP WebSocket 连接失败';
      }
      const isOpen: boolean = await openPromise;
      if (!isOpen) {
        return 'CDP WebSocket 未在 10 秒内打开';
      }
      CdpPassiveSniffer.ws = ws;
      CdpPassiveSniffer.wsConnected = true;
      logInfo(`旁听：CDP 已连接（目标页 ${target.url.substring(0, 100)}）`);
      // Network.enable 的结果必须判读：这是本实验的第一道门
      try {
        await CdpPassiveSniffer.sendCommand('Network.enable', '');
        logInfo('旁听：Network.enable 成功');
      } catch (e) {
        const msg: string = (e as Error).message;
        logWarn(`旁听：Network.enable 失败：${msg}`);
        return `Network.enable 失败：${msg}`;
      }
      // Runtime 域（播放器控制用）：失败只降级为无控制权，不判死会话
      try {
        await CdpPassiveSniffer.sendCommand('Runtime.enable', '');
        s.runtimeOk = true;
        logInfo('旁听：Runtime.enable 成功（可探播放器上下文）');
      } catch (e) {
        logWarn(`旁听：Runtime.enable 失败（仅被动监听）：${(e as Error).message}`);
      }
      return '';
    } catch (e) {
      return `CDP 连接失败: ${(e as Error).message}`;
    }
  }

  private static onWsDead(err: Error): void {
    const wasConnected: boolean = CdpPassiveSniffer.wsConnected;
    CdpPassiveSniffer.ws = null;
    CdpPassiveSniffer.wsConnected = false;
    CdpPassiveSniffer.pendingCommands.forEach((cmd: PendingCmd, id: number) => {
      CdpPassiveSniffer.pendingCommands.delete(id);
      clearTimeout(cmd.timer);
      cmd.reject(err);
    });
    const s: SniffSession | null = CdpPassiveSniffer.session;
    if (wasConnected && s && !s.ended) {
      logWarn(`旁听：${err.message}`);
      CdpPassiveSniffer.endSession(s, err.message, true);
    }
  }

  /**
   * r556：宿主在场探针——拉一次 CDP 目标列表，宿主目标在场即判活。
   * 认人两条（任一命中）：①任一 page 目标 URL 带宿主片段标记 #odh518
   * （宿主的静息页与载入的来源页都带标记，见 SniffHost.markedUrl）；
   * ②目标 id 命中 hostTargetId 缓存（标记万一没出现在 URL 里时的保险，
   * 与 preConnect 的 r539 ③同口径）。探针结果同步登记进 SniffHost 的
   * 后台在场标记（markBackgroundAlive），供补抓泵起轮门等同步判读者
   * 现查；端点不应答/列表失败一律判不在场（保守，不误放行）。
   *
   * r591（后台续跑兜底）：CDP 端点在后台偶发 2300028 Operation timeout
   * （真机见 5s/36s 两次），此时 listTargets 失败、本探针判不在场，四道
   * 下游门（会话门/补抓泵起轮门/挂起补片门/切后台日志）随之全关，后台补片
   * 彻底停摆——哪怕进程其实被 长时任务 保活、宿主 Web 仍在后台取片。
   * 兜底：后台 + 长时任务在持（=系统允许后台跑、保活开关已开）时，CDP
   * 探针失败不再直接判死，而是"暂判在场"放行下游门继续尝试；真拿不到片
   * 由挂起补片既有的"连续 6 轮真尝试零进展"安全阀收口，不会无限空转。
   * 前台行为、保活关闭（无长时任务）行为一律不变。
   */
  static async probeHostAlive(): Promise<boolean> {
    let alive: boolean = false;
    let endpointOk: boolean = false;
    try {
      const targets: CdpTargetInfo[] = await CdpPassiveSniffer.listTargets();
      endpointOk = true;
      for (const t of targets) {
        if (t.url.indexOf(SniffHost.URL_MARK) >= 0) {
          alive = true;
          break;
        }
        if (CdpPassiveSniffer.hostTargetId.length > 0 && t.id === CdpPassiveSniffer.hostTargetId) {
          alive = true;
          break;
        }
      }
    } catch (e) {
      alive = false;
    }
    // r591：端点不应答（超时类失败）且处于后台、长时任务在持 → 暂判在场兜底。
    // 只在"端点根本没应答"时兜底：端点正常应答但列表里确实没有宿主标记，
    // 说明宿主 Web 真分离了，那是一次诚实的不在场，不放行。
    if (!alive && !endpointOk && !WebViewFetcher.isAppForeground() && BackgroundRunner.isRunning()) {
      logWarn('旁听：后台 CDP 端点超时但长时任务在持，暂判宿主在场兜底放行补片（r591）');
      alive = true;
    }
    SniffHost.markBackgroundAlive(alive);
    return alive;
  }

  private static async listTargets(): Promise<CdpTargetInfo[]> {
    const request: http.HttpRequest = http.createHttp();
    // r538 诊断（只记日志、不改连接行为）：与 CdpFetcher.listTargets 同口径——
    // 失败时记阶段/耗时/错误码，区分端点不应答与后续 WS 阶段失败。
    const startedAt: number = Date.now();
    try {
      const response: http.HttpResponse = await request.request(
        `http://127.0.0.1:${CdpPassiveSniffer.PORT}/json`, {
          method: http.RequestMethod.GET,
          expectDataType: http.HttpDataType.STRING,
          connectTimeout: 5000,
          readTimeout: 5000
        });
      if (response.responseCode !== 200) {
        throw new Error(`HTTP ${response.responseCode}`);
      }
      return CdpPassiveSniffer.parseTargets(response.result as string);
    } catch (e) {
      const be: BusinessError = e as BusinessError;
      logWarn(`旁听诊断：listTargets 失败（用时 ${Date.now() - startedAt}ms，错误码 ${be.code}，${be.message}）`);
      throw new Error(be.message);
    } finally {
      request.destroy();
    }
  }

  private static parseTargets(json: string): CdpTargetInfo[] {
    const targets: CdpTargetInfo[] = [];
    const objRe: RegExp = /\{[^{}]*\}/g;
    let m: RegExpExecArray | null;
    while ((m = objRe.exec(json)) !== null) {
      const obj: string = m[0];
      if (CdpPassiveSniffer.extractString(obj, 'type') !== 'page') {
        continue;
      }
      const url: string = CdpPassiveSniffer.extractString(obj, 'url');
      const wsUrl: string = CdpPassiveSniffer.extractString(obj, 'webSocketDebuggerUrl');
      const id: string = CdpPassiveSniffer.extractString(obj, 'id');
      const title: string = CdpPassiveSniffer.extractString(obj, 'title');
      if (url.length > 0 && wsUrl.length > 0) {
        targets.push({ id, url, wsUrl, title });
      }
    }
    return targets;
  }

  /**
   * r518：锁定宿主目标（三层，命中哪层记哪层日志）：
   * ① URL 带宿主片段标记 #odh518——宿主载入时打的，用户的浏览器页永远没有；
   * ② 导航前快照里该 id 还不在目标页上（刚被宿主导航过去的才是宿主）；
   * ③ 兜底：r517 旧口径（同 host 首个匹配）——命中时记警告：此时浏览器页
   *    与宿主页无法区分，误连浏览器页则回到 r517 行为（回首页会断）。
   */
  private static pickHostTarget(targets: CdpTargetInfo[], referer: string,
    beforeUrls: Map<string, string>): CdpTargetInfo | null {
    if (targets.length === 0) {
      return null;
    }
    for (let i: number = 0; i < targets.length; i++) {
      if (targets[i].url.indexOf(SniffHost.URL_MARK) >= 0) {
        logInfo('旁听：宿主目标已锁定（规则：URL 片段标记）');
        return targets[i];
      }
    }
    let host: string = referer.replace(/^https?:\/\//, '');
    const slash: number = host.indexOf('/');
    if (slash >= 0) {
      host = host.substring(0, slash);
    }
    if (host.length > 0) {
      for (let i: number = 0; i < targets.length; i++) {
        if (targets[i].url.indexOf(host) < 0) {
          continue;
        }
        const before: string | undefined = beforeUrls.get(targets[i].id);
        if (before === undefined || before.indexOf(host) < 0) {
          logInfo('旁听：宿主目标已锁定（规则：导航前快照对比）');
          return targets[i];
        }
      }
      for (let i: number = 0; i < targets.length; i++) {
        if (targets[i].url.indexOf(host) >= 0) {
          logWarn('旁听：宿主目标锁定降级（规则：同 host 首个匹配，可能误连浏览器页）');
          return targets[i];
        }
      }
    }
    return targets[0];
  }

  private static sendCommand(method: string, paramsJson: string): Promise<string> {
    return new Promise<string>((resolve: (resultJson: string) => void,
      reject: (err: Error) => void) => {
      const ws: webSocket.WebSocket | null = CdpPassiveSniffer.ws;
      if (!ws || !CdpPassiveSniffer.wsConnected) {
        reject(new Error('旁听：CDP 未连接'));
        return;
      }
      const id: number = CdpPassiveSniffer.nextMsgId++;
      const timeoutMs: number = method === 'Runtime.evaluate' ?
        CdpPassiveSniffer.CMD_TIMEOUT_EVAL_MS :
        (method === 'Network.getResponseBody' ? CdpPassiveSniffer.CMD_TIMEOUT_BODY_MS :
          CdpPassiveSniffer.CMD_TIMEOUT_MS);
      const timer: number = setTimeout(() => {
        CdpPassiveSniffer.pendingCommands.delete(id);
        CdpPassiveSniffer.noteCdpTimeout(method);
        reject(new Error(`旁听：CDP 命令超时: ${method}`));
      }, timeoutMs);
      CdpPassiveSniffer.pendingCommands.set(id, { resolve, reject, timer });
      const msg: string = paramsJson.length > 0 ?
        `{"id":${id},"method":"${method}","params":${paramsJson}}` :
        `{"id":${id},"method":"${method}"}`;
      ws.send(msg).then((sent: boolean) => {
        if (!sent) {
          const p: PendingCmd | undefined = CdpPassiveSniffer.pendingCommands.get(id);
          if (p) {
            CdpPassiveSniffer.pendingCommands.delete(id);
            clearTimeout(p.timer);
            p.reject(new Error(`旁听：CDP 发送失败: ${method}`));
          }
        }
      }).catch((e: Error) => {
        const p: PendingCmd | undefined = CdpPassiveSniffer.pendingCommands.get(id);
        if (p) {
          CdpPassiveSniffer.pendingCommands.delete(id);
          clearTimeout(p.timer);
          p.reject(e);
        }
      });
    });
  }

  // ---------------- CDP 事件分发 ----------------

  private static onWsMessage(data: string): void {
    if (CdpPassiveSniffer.msgLogCount < 3) {
      CdpPassiveSniffer.msgLogCount++;
      logInfo(`旁听：CDP 收到消息 #${CdpPassiveSniffer.msgLogCount}: ${data.substring(0, 150)}`);
    }
    if (data.indexOf('"method":"Network.requestWillBeSent"') >= 0) {
      // r527 诊断：只为捕获播放器分片请求的完整请求头，捕获后即空转返回
      CdpPassiveSniffer.onRequestWillBeSent(data);
      return;
    }
    if (data.indexOf('"method":"Network.responseReceived"') >= 0) {
      CdpPassiveSniffer.onResponseReceived(data);
      return;
    }
    if (data.indexOf('"method":"Network.loadingFinished"') >= 0) {
      CdpPassiveSniffer.onLoadingFinished(data);
      return;
    }
    if (data.indexOf('"method":"Network.loadingFailed"') >= 0) {
      CdpPassiveSniffer.onLoadingFailed(data);
      return;
    }
    if (data.indexOf('"method":"Runtime.executionContextCreated"') >= 0) {
      CdpPassiveSniffer.onContextCreated(data);
      return;
    }
    if (data.indexOf('"method":"Runtime.executionContextDestroyed"') >= 0) {
      CdpPassiveSniffer.onContextDestroyed(data);
      return;
    }
    if (data.indexOf('"id":') >= 0) {
      const id: number = CdpPassiveSniffer.extractNumber(data, 'id');
      const cmd: PendingCmd | undefined = CdpPassiveSniffer.pendingCommands.get(id);
      if (!cmd) {
        return;
      }
      CdpPassiveSniffer.pendingCommands.delete(id);
      clearTimeout(cmd.timer);
      if (data.indexOf('"error"') >= 0) {
        cmd.reject(new Error(`CDP 命令出错: ${CdpPassiveSniffer.extractString(data, 'message')}`));
        return;
      }
      CdpPassiveSniffer.noteCdpSuccess();
      cmd.resolve(data);
    }
  }

  /** 播放器（或页面任何代码）发出的分片响应到了：只登记，不干预。 */
  private static onResponseReceived(data: string): void {
    const s: SniffSession | null = CdpPassiveSniffer.session;
    if (!s || s.ended || s.tornDown) {
      return;
    }
    const requestId: string = CdpPassiveSniffer.extractString(data, 'requestId');
    const url: string = CdpPassiveSniffer.extractString(data, 'url');
    if (requestId.length === 0 || url.length === 0) {
      return;
    }
    const status: number = CdpPassiveSniffer.extractNumber(data, 'status');
    const respType: string = CdpPassiveSniffer.extractString(data, 'type');
    const mime: string = CdpPassiveSniffer.extractString(data, 'mimeType');
    // r520 诊断：每条响应先记样本/计数（无论是否匹配），以下匹配分支行为不变
    CdpPassiveSniffer.diagNoteResponse(s, url, respType, status, mime);
    // r531：记下「哪个 frame 向清单主机发过请求」——清单（.m3u8）与分片
    // 同主机，播放器脚本开始工作后先拉清单、再拉分片，这个信号比分片
    // 流量更早出现；只供等待就绪状态判读，不参与 r528 打分与抄取匹配
    // r600：子域名漂移兼容——主机相等或路径落在期望分片目录/清单目录内
    // 都算「播放器脚本已工作」信号（认片本身早已按路径/序号，见下方四级）
    if ((s.diagExpectHost.length > 0 &&
      CdpPassiveSniffer.diagHostOf(url) === s.diagExpectHost) ||
      (s.diagExpectPathDir.length > 0 &&
        CdpPassiveSniffer.pathOnlyOf(url).indexOf(s.diagExpectPathDir) === 0)) {
      const hostFrame: string = CdpPassiveSniffer.extractString(data, 'frameId');
      if (hostFrame.length > 0) {
        s.playlistHostFrames.add(hostFrame);
      }
    }
    // r547：媒体清单响应先行截获——播放器现拉的清单是地址表的刷新源，
    // 不是分片、更不是落选。命中刷新口径（同目录/同变体 + .m3u8 或
    // mpegurl）且 2xx 时登记待取正文（节流：忙/间隔内只放行一份），
    // 正文在 onLoadingFinished 取到后刷表；清单响应一律不再走下面的
    // 认片/落选路径。清单在宿主页载入阶段就到，刷新通常赶在起播与
    // 首轮扫掠之前落表——问题片的第一次请求就能精确命中当场抄下。
    if (status >= 200 && status < 300 &&
      CdpPassiveSniffer.isRefreshablePlaylist(s, url, mime)) {
      if (!s.playlistFetchBusy &&
        Date.now() - s.lastPlaylistFetchAt >= CdpPassiveSniffer.PLAYLIST_FETCH_GAP_MS) {
        s.playlistReqs.set(requestId, { url: url, gen: s.navGen });
      }
      return;
    }
    let idx: number | undefined = s.urlToIndex.get(CdpPassiveSniffer.pathKeyOf(url));
    // r553：本响应是否经序号级认下（认下后把现行地址登记进补片地址
    // 表，见下方 requestIndex 登记处）
    let indexClaimed: boolean = false;
    if (idx === undefined) {
      // r546：精确键未命中 → 容错认片（三级，全部只认清单内唯一键）：
      // 去查询串全路径 → 兄弟键（变体目录不同）→ 文件名。背景见会话
      // 字段处定案：清单登记地址与播放器实际请求只要在任一层有别，
      // 精确匹配就永远认不下那一片；容错认下后走与精确命中完全相同
      // 的后续流程（状态/已覆盖校验、抄体落盘），并留一行认片日志。
      const pOnly: string = CdpPassiveSniffer.pathOnlyOf(url);
      let via: string = '';
      idx = s.pathOnlyToIndex.get(pOnly);
      if (idx !== undefined) {
        via = '去查询串路径';
      } else {
        idx = s.siblingPathToIndex.get(CdpPassiveSniffer.siblingKeyOf(pOnly));
        if (idx !== undefined) {
          via = '兄弟键（变体目录不同）';
        } else {
          const fnSlash: number = pOnly.lastIndexOf('/');
          const fn: string = fnSlash >= 0 ? pOnly.substring(fnSlash + 1) : pOnly;
          idx = s.fileNameToIndex.get(fn);
          if (idx !== undefined) {
            via = '文件名';
          } else {
            // r553：序号级（第四级）——文件名整体对不上（同源姊妹主机
            // 漂移后文件名变体、或随机伪装扩展名不同）时，按文件名里
            // 编码的分片序号指纹认片：目录全等 + 序号模板全等 + 全
            // 场唯一命中才认（防误认约束见 buildIndexClaimSigs 注）。
            // 2026-12-10 实证：jd60 两家主机同目录、同 base64 文件名
            // 干（解码含序号），仅伪装扩展名不同（.txt/.woff2/.vtt
            // 随机轮换），前三级全灭、第 1690 片 200 响应被落选。
            idx = CdpPassiveSniffer.matchByIndexClaim(s, url, fn);
            if (idx !== undefined) {
              via = '序号指纹（目录+序号模板）';
              indexClaimed = true;
            }
          }
        }
      }
      if (idx === undefined) {
        // r547：落选也可能是「地址脱钩片的现行地址」——2xx 且落在期望
        // 目录内时按扫掠目标留痕为候选地址（拿不准不记，见函数内注）
        CdpPassiveSniffer.noteCandidateAddress(s, url, status, mime);
        CdpPassiveSniffer.diagLogRejectUnmatched(s, url, respType, status);
        return;
      }
      if (!s.fallbackNoted.has(idx)) {
        s.fallbackNoted.add(idx);
        logInfo(`旁听：分片响应经${via}认下第 ${idx} 片（清单登记地址与播放器实际请求不完全一致）`);
      }
    }
    // r528：路径对上了分片——记下发出它的 frameId（候选打分最强信号：
    // 哪个 frame 在发分片，哪个 frame 里就是真播放器）
    const frameId: string = CdpPassiveSniffer.extractString(data, 'frameId');
    if (frameId.length > 0) {
      s.trafficFrames.add(frameId);
    }
    // r525：路径对上了即同一片——主机名与清单不同只是 CDN 轮换，记一行
    // 信息日志（每会话至多一行），不再作为落选理由
    if (!s.hostMismatchNoted && s.diagExpectHost.length > 0) {
      const respHost: string = CdpPassiveSniffer.diagHostOf(url);
      if (respHost.length > 0 && respHost !== s.diagExpectHost) {
        s.hostMismatchNoted = true;
        logInfo(`旁听：播放器主机名与清单不同（实际 ${respHost} ≠ 清单 ${s.diagExpectHost}），按路径匹配分片`);
      }
    }
    if (status >= 400) {
      if (!s.anomalyLogged.has(idx)) {
        s.anomalyLogged.add(idx);
        logWarn(`旁听：播放器请求第 ${idx} 片回 HTTP ${status}（连播放器自己的请求都被拒，异常）`);
      }
      return;
    }
    if (status < 200 || status >= 300) {
      CdpPassiveSniffer.diagLogRejectMatched(s, idx,
        `状态不符（status=${status}，type=${respType.length > 0 ? respType : '?'}）`);
      return;
    }
    if (s.covered.has(idx)) {
      CdpPassiveSniffer.diagLogRejectMatched(s, idx, '已抄过（重复响应）');
      return;
    }
    if (indexClaimed) {
      // r553：序号认下 = 这条现行地址（可能已跨主机漂移）就是该片的
      // 当前真地址——登记进 r547 的补片现行地址表，后续该片若仍需
      // 补抓（本响应正文没抄成等），补片链直接用它、不再撞清单里的
      // 旧地址。与清单刷新落表同一张表、同口径（按序号对位、与主机
      // 无关——刷新落表本就按序号 host 无关地改 segUriByIndex 并写
      // 本表，见 applyPlaylistRefresh）。
      let perTask: Map<number, string> | undefined =
        CdpPassiveSniffer.liveAddresses.get(s.taskId);
      if (!perTask) {
        perTask = new Map<number, string>();
        CdpPassiveSniffer.liveAddresses.set(s.taskId, perTask);
      }
      if (perTask.get(idx) !== url) {
        perTask.set(idx, url);
        logInfo(`旁听：序号认片：第 ${idx} 片现行地址已登记（补片可用，与清单登记地址不同源）`);
      }
    }
    s.requestIndex.set(requestId, { idx: idx, gen: s.navGen });
    s.matchedResponses++;
    if (s.matchedResponses === 1) {
      const type: string = CdpPassiveSniffer.extractString(data, 'type');
      logInfo(`旁听：首次监听到播放器分片响应（第 ${idx} 片，类型 ${type.length > 0 ? type : '?'}，状态 ${status}）`);
    }
  }

  /** 响应体已就绪：getResponseBody 抄出来落盘。这是本实验的判定点。 */
  private static onLoadingFinished(data: string): void {
    const s: SniffSession | null = CdpPassiveSniffer.session;
    if (!s) {
      return;
    }
    const requestId: string = CdpPassiveSniffer.extractString(data, 'requestId');
    if (requestId.length === 0) {
      return;
    }
    // r547：清单响应到齐——取正文刷新地址表（与抄片走同一条
    // getResponseBody 通道，但正文只在内存里解析、不落盘）
    const playlistReg: PlaylistReg | undefined = s.playlistReqs.get(requestId);
    if (playlistReg !== undefined) {
      s.playlistReqs.delete(requestId);
      // r602：旧代清单登记（重载前发出）正文已失效，静默跳过
      if (playlistReg.gen !== s.navGen || s.tornDown || s.ended) {
        return;
      }
      const playlistUrl: string = playlistReg.url;
      s.playlistFetchBusy = true;
      s.lastPlaylistFetchAt = Date.now();
      CdpPassiveSniffer.sendCommand('Network.getResponseBody',
        `{"requestId":${JSON.stringify(requestId)}}`)
        .then((msg: string) => {
          s.playlistFetchBusy = false;
          if (CdpPassiveSniffer.session !== s || s.tornDown || s.ended) {
            return;
          }
          CdpPassiveSniffer.onPlaylistBody(s, playlistUrl, msg);
        })
        .catch((e: Error) => {
          s.playlistFetchBusy = false;
          // r602：No resource = 正文已被浏览器回收（多为重载后旧
          // requestId），不是刷新通道故障，静默跳过不刷警告
          if (e.message.indexOf('No resource with given identifier') < 0) {
            logWarn(`旁听：清单刷新取正文失败: ${e.message}`);
          }
        });
      return;
    }
    const reg: RequestReg | undefined = s.requestIndex.get(requestId);
    if (reg === undefined) {
      return;
    }
    s.requestIndex.delete(requestId);
    // r602：旧代登记（重载/导航前发出）直接跳过——正文已被回收，
    // 入队照发 getResponseBody 只会回 No resource 并误计失败
    if (reg.gen !== s.navGen) {
      return;
    }
    const idx: number = reg.idx;
    if (s.covered.has(idx) || s.tornDown) {
      return;
    }
    // r548：不再当场取正文+投递 worker——入背压队列，由 pumpBodyJobs
    // 串行处理（同一时刻管线里只一份正文，见 SniffSession.bodyJobs）。
    // 正文改在泵到该片时才取回：扫掠交付速率约 1–3 秒/片、单片管线
    // 处理远快于此，队列常态近空，正文被浏览器回收的窗口与 r537 前的
    // 主线程串行实现同量级；真被回收时走既有 onBodyFail 口径回落。
    s.bodyJobs.push({ idx: idx, requestId: requestId, gen: reg.gen });
    CdpPassiveSniffer.pumpBodyJobs(s);
  }

  /**
   * r548：正文抄取的串行背压泵。每次只放行一项：getResponseBody 取回
   * 正文 → TaskPool 流式解码落盘（SniffBodyWorker）→ 记账/失败处理与
   * r537 的回调逐项一致 → 再放行下一项。会话已收尾/拆除时停泵清队
   * （排队项的等待者已由 endSession 结算，丢弃无消费方）。
   */
  private static pumpBodyJobs(s: SniffSession): void {
    if (s.bodyBusy) {
      return;
    }
    if (CdpPassiveSniffer.session !== s || s.tornDown || s.ended) {
      s.bodyJobs.length = 0;
      return;
    }
    const job: BodyJob | undefined = s.bodyJobs.shift();
    if (job === undefined) {
      return;
    }
    // r602：旧代排队项（登记后发生过重载/导航）静默丢弃、继续泵
    // 下一项，不发注定 No resource 的 getResponseBody、不计失败
    if (job.gen !== s.navGen) {
      CdpPassiveSniffer.pumpBodyJobs(s);
      return;
    }
    const idx: number = job.idx;
    // r606：降级期跳过正文抄取——宿主繁忙时逐片等满超时只堵串行泵、
    // 让排队正文级联过期；跳过不计失败（onBodyFail 认标记），缺片由
    // 扫掠 re-seek 或挂起补片 fetch 收口
    if (CdpPassiveSniffer.isCdpDegraded()) {
      CdpPassiveSniffer.onBodyFail(s, idx, 'CDP 熔断降级跳过正文抄取');
      CdpPassiveSniffer.pumpBodyJobs(s);
      return;
    }
    s.bodyBusy = true;
    const copyStart: number = Date.now();
    CdpPassiveSniffer.sendCommand('Network.getResponseBody',
      `{"requestId":${JSON.stringify(job.requestId)}}`)
      .then((msg: string) => {
        if (CdpPassiveSniffer.session !== s || s.tornDown) {
          s.bodyBusy = false;
          return;
        }
        // r537：提取 body + 解码 + 写盘整段卸 TaskPool（见 SniffBodyWorker，
        // r548 起为流式分块实现）——原先这三步全在主线程同步做（数 MB
        // 原文正则提取 + base64 解码 + 同步写盘），旁听期间每片约 0.6 秒
        // 压着 UI 线程、全应用跟着卡。记账仍在本回调兑现后做：落盘完成
        // 才记已抄，时序/失败口径不变。
        const tmpPath: string = CdpPassiveSniffer.tmpPathFor(s, idx);
        taskpool.execute(new taskpool.Task(sniffBodyToFile, msg, tmpPath))
          .then((res: object) => {
            const r: SniffBodyResult = res as SniffBodyResult;
            // 会话已收尾/拆除：这片迟到的落盘无人消费——waiter 已被
            // endSession 拒掉、stopSession 只清已记账的片，这里自删不记账，
            // 免留孤儿文件（与原同步实现的差别仅此：原实现写盘期间不可能
            // 发生收尾，现在多一道迟到守卫，语义等价）。
            if (CdpPassiveSniffer.session !== s || s.tornDown || s.ended) {
              try {
                fs.unlinkSync(tmpPath);
              } catch (e) {
                // 不存在/删不掉都不阻塞
              }
              s.bodyBusy = false;
              return;
            }
            s.bodyBusy = false;
            if (!r.ok) {
              CdpPassiveSniffer.onBodyFail(s, idx, r.err);
            } else {
              CdpPassiveSniffer.onBodyLanded(s, idx, r.bytes, copyStart);
            }
            CdpPassiveSniffer.pumpBodyJobs(s);
          })
          .catch((e: Error) => {
            s.bodyBusy = false;
            CdpPassiveSniffer.onBodyFail(s, idx, e.message);
            CdpPassiveSniffer.pumpBodyJobs(s);
          });
      })
      .catch((e: Error) => {
        s.bodyBusy = false;
        CdpPassiveSniffer.onBodyFail(s, idx, e.message);
        CdpPassiveSniffer.pumpBodyJobs(s);
      });
  }

  /** r537：分片正文已由 worker 落盘——主线程记账（与卸载前的同步实现逐项一致）。 */
  private static onBodyLanded(s: SniffSession, idx: number, bytes: number, copyStart: number): void {
    s.covered.add(idx);
    s.captured++;
    s.bodyOk++;
    s.lastCaptureAt = Date.now();
    s.lastCaptureMs = Date.now() - copyStart;
    if (s.bodyOk === 1) {
      logInfo(`旁听：首片抄取成功（第 ${idx} 片，${bytes} 字节，首片耗时 ${s.startedAt > 0 ? Date.now() - s.startedAt : -1}ms）——getResponseBody 对播放器响应可用`);
    } else if (s.captured % 10 === 0) {
      logInfo(`旁听：已抄到 ${s.covered.size}/${s.total} 片`);
    }
    CdpPassiveSniffer.settleWaiters(s, idx, null);
    // r529：探针电池已解耦到「请求头捕获成功」那一刻点火（见
    // onRequestWillBeSent），此处不再触发——变体对不上、零抄取时
    // 电池照样能跑，门禁问题先于变体问题得到答案。
    if (s.covered.size >= s.total) {
      CdpPassiveSniffer.endSession(s, '全部覆盖', false);
    }
  }

  private static onBodyFail(s: SniffSession, idx: number, msg: string): void {
    if (CdpPassiveSniffer.session !== s || s.ended) {
      return;
    }
    // r602：No resource = 该 requestId 的正文已被浏览器回收（重载后
    // 旧代在途项、或队列等待过久被逐出），不是 getResponseBody 通道
    // 不可用——不计 bodyFail、不触发「连续失败判死」，扫掠会重新
    // seek 逼播放器再发该片。2026-12-14 真机片 77/81/88 均此形。
    // r606：熔断降级跳过同理不计失败、不触发判死
    if (msg.indexOf('CDP 熔断降级') >= 0) {
      logInfo(`旁听：第 ${idx} 片正文抄取因 CDP 降级跳过（不计失败），待扫掠逼取或补片 fetch 收口`);
      return;
    }
    if (msg.indexOf('No resource with given identifier') >= 0) {
      logInfo(`旁听：第 ${idx} 片正文已被浏览器回收（No resource，多为重载后旧请求），跳过不计失败，扫掠将重新逼取`);
      return;
    }
    s.bodyFail++;
    if (s.firstBodyError.length === 0) {
      s.firstBodyError = msg;
    }
    logWarn(`旁听：getResponseBody 失败（第 ${idx} 片）: ${msg}`);
    // 一次失败可能是正文被浏览器提前回收；零成功 + 连续两次失败 = 方法
    // 在这条 CDP 上不可用（报错/无此方法），实验到此收尾、别陪它耗扫掠预算。
    if (s.bodyOk === 0 && s.bodyFail >= 2) {
      CdpPassiveSniffer.endSession(s,
        `getResponseBody 不可用（连续失败，首个错误：${s.firstBodyError}）`, true);
    }
  }

  private static onLoadingFailed(data: string): void {
    const s: SniffSession | null = CdpPassiveSniffer.session;
    if (!s) {
      return;
    }
    const requestId: string = CdpPassiveSniffer.extractString(data, 'requestId');
    if (requestId.length === 0) {
      return;
    }
    // r547：清单请求失败——清掉待取正文登记（本轮不刷新，后续清单响应再试）
    if (s.playlistReqs.has(requestId)) {
      s.playlistReqs.delete(requestId);
      return;
    }
    const reg: RequestReg | undefined = s.requestIndex.get(requestId);
    if (reg === undefined) {
      return;
    }
    s.requestIndex.delete(requestId);
    const idx: number = reg.idx;
    if (!s.anomalyLogged.has(idx)) {
      s.anomalyLogged.add(idx);
      const errText: string = CdpPassiveSniffer.extractString(data, 'errorText');
      logWarn(`旁听：播放器分片请求失败（第 ${idx} 片）: ${errText.length > 0 ? errText : '网络错误'}`);
    }
  }

  // ---------------- r520 诊断（只记日志，不改任何匹配/抄取行为） ----------------

  private static diagHostOf(url: string): string {
    const m: RegExpExecArray | null = /^https?:\/\/([^\/]+)/.exec(url);
    return m ? m[1] : '';
  }

  /**
   * r547：从 segUriByIndex 整表重建全部认片索引（精确键 / r546 容错
   * 三级键 / r529 诊断兄弟表 / 判读对照表）。建会话时调一次，会话内
   * 清单刷新每改动一批地址后再调一次；规则与原 startSession 内联建表
   * 逐项一致：精确键按 pathname+search（r525，主机名不参与）；容错键
   * 先计数、仅登记清单内唯一键（r546，歧义键整表不用，宁漏勿错认）。
   */
  private static rebuildIndexes(s: SniffSession): void {
    s.urlToIndex.clear();
    s.pathOnlyToIndex.clear();
    s.siblingPathToIndex.clear();
    s.fileNameToIndex.clear();
    s.diagSiblingIndex.clear();
    s.diagUriByIndex.clear();
    const pathOnlyCount: Map<string, number> = new Map<string, number>();
    const siblingCount: Map<string, number> = new Map<string, number>();
    const fileNameCount: Map<string, number> = new Map<string, number>();
    const countKey = (m: Map<string, number>, k: string): void => {
      if (k.length > 0) {
        m.set(k, (m.get(k) ?? 0) + 1);
      }
    };
    s.segUriByIndex.forEach((uri: string, index: number) => {
      // r525：按路径（pathname+search）建索引——主机名会被 CDN 轮换
      //（r524 真机 hunter-blog 清单 vs softtruepath 取片），路径才是片的身份
      s.urlToIndex.set(CdpPassiveSniffer.pathKeyOf(uri), index);
      // r527 诊断：序号 → 完整 URI（r529 起只留作判读对照）
      s.diagUriByIndex.set(index, uri);
      // r529 诊断：兄弟变体键（祖父目录/文件名）→ 序号，仅画像捕获用
      const segPath: string = CdpPassiveSniffer.pathKeyOf(uri);
      const segSlash: number = segPath.lastIndexOf('/');
      if (segSlash > 0) {
        const segDir: string = segPath.substring(0, segSlash);
        const segParentSlash: number = segDir.lastIndexOf('/');
        const segGrand: string = segParentSlash >= 0 ? segDir.substring(0, segParentSlash) : '';
        const sibKey: string = `${segGrand}/${segPath.substring(segSlash + 1)}`;
        if (!s.diagSiblingIndex.has(sibKey)) {
          s.diagSiblingIndex.set(sibKey, index);
        }
      }
      // r546：容错索引的三种键（全部基于去查询串的 pathname）
      const pOnly: string = CdpPassiveSniffer.pathOnlyOf(uri);
      countKey(pathOnlyCount, pOnly);
      countKey(siblingCount, CdpPassiveSniffer.siblingKeyOf(pOnly));
      const fnSlash: number = pOnly.lastIndexOf('/');
      countKey(fileNameCount, fnSlash >= 0 ? pOnly.substring(fnSlash + 1) : pOnly);
    });
    s.segUriByIndex.forEach((uri: string, index: number) => {
      const pOnly: string = CdpPassiveSniffer.pathOnlyOf(uri);
      if (pathOnlyCount.get(pOnly) === 1) {
        s.pathOnlyToIndex.set(pOnly, index);
      }
      const sibKey: string = CdpPassiveSniffer.siblingKeyOf(pOnly);
      if (siblingCount.get(sibKey) === 1) {
        s.siblingPathToIndex.set(sibKey, index);
      }
      const fnSlash: number = pOnly.lastIndexOf('/');
      const fn: string = fnSlash >= 0 ? pOnly.substring(fnSlash + 1) : pOnly;
      if (fileNameCount.get(fn) === 1) {
        s.fileNameToIndex.set(fn, index);
      }
    });
    // r553：序号认片签名表（防误认约束见 buildIndexClaimSigs 注）——
    // 逐片从已存地址解析，解析不出序号指纹的片不登记（该片仍走其
    // 余各级，序号级对它天然落选）
    s.indexClaimByIndex.clear();
    s.segUriByIndex.forEach((uri: string, index: number) => {
      const sigs: IndexClaimSig[] = CdpPassiveSniffer.buildIndexClaimSigs(index, uri);
      if (sigs.length > 0) {
        s.indexClaimByIndex.set(index, sigs);
      }
    });
  }

  /**
   * r547：响应是否「可用于刷新地址表的媒体清单」——路径以 .m3u8 结尾
   * 或 mime 为 mpegurl 系，且清单目录与任务分片目录同目录、或恰为其
   * 父目录（变体清单常在上一层，如 /oo5/<哈希>/video.m3u8 对
   * /oo5/<哈希>/qd/ 分片）。主机名不参与判定（同 r525 口径，CDN 会
   * 把清单与分片分到不同主机名）。
   */
  private static isRefreshablePlaylist(s: SniffSession, url: string, mime: string): boolean {
    if (s.diagExpectPathDir.length === 0) {
      return false;
    }
    const pOnly: string = CdpPassiveSniffer.pathOnlyOf(url);
    const isPl: boolean = pOnly.toLowerCase().endsWith('.m3u8') ||
      mime.toLowerCase().indexOf('mpegurl') >= 0;
    if (!isPl) {
      return false;
    }
    const slash: number = pOnly.lastIndexOf('/');
    if (slash < 0) {
      return false;
    }
    const pDir: string = pOnly.substring(0, slash + 1);
    if (pDir === s.diagExpectPathDir) {
      return true;
    }
    // 父目录：期望目录恰好比清单目录多一级
    if (s.diagExpectPathDir.indexOf(pDir) === 0) {
      const rest: string = s.diagExpectPathDir.substring(pDir.length);
      return rest.length > 1 && rest.endsWith('/') &&
        rest.indexOf('/') === rest.length - 1;
    }
    return false;
  }

  /**
   * r547：会话内清单刷新——拿播放器现拉的媒体清单正文按序号刷新待抄
   * 地址表。防串片三闸：含 #EXT-X-STREAM-INF 的是主清单（只有子清单
   * 引用）→ 静默跳过、继续等媒体清单；解析出的分片数与存量总数不一
   * 致 → 整表不刷新并记一行（上限 3 条）；只改未抄片，已抄/已写盘片
   * 的登记地址不动。改动后整表重建认片索引，并把新地址存进静态表现
   * 行地址表供会话外（看门狗/补片链）取用；逐片一行日志，只记变更片。
   */
  private static applyPlaylistRefresh(s: SniffSession, playlistUrl: string, text: string): void {
    if (text.indexOf('#EXTM3U') < 0) {
      return;
    }
    if (text.indexOf('#EXT-X-STREAM-INF') >= 0) {
      return;
    }
    const fresh: string[] = [];
    for (const rawLine of text.split('\n')) {
      const line: string = rawLine.trim();
      if (line.length > 0 && !line.startsWith('#')) {
        fresh.push(resolveUrl(playlistUrl, line));
      }
    }
    if (fresh.length !== s.total) {
      if (s.refreshMismatchLogs < 3) {
        s.refreshMismatchLogs++;
        logWarn(`旁听：清单刷新：会话清单分片数 ${fresh.length} 与存量 ${s.total} 不一致，整表不刷新（防串片）`);
      }
      return;
    }
    const changed: number[] = [];
    for (let i: number = 0; i < fresh.length; i++) {
      if (s.covered.has(i)) {
        continue;
      }
      const cur: string | undefined = s.segUriByIndex.get(i);
      if (cur !== undefined && cur !== fresh[i]) {
        changed.push(i);
      }
    }
    if (changed.length === 0) {
      return;
    }
    for (const i of changed) {
      s.segUriByIndex.set(i, fresh[i]);
    }
    CdpPassiveSniffer.rebuildIndexes(s);
    let perTask: Map<number, string> | undefined = CdpPassiveSniffer.liveAddresses.get(s.taskId);
    if (!perTask) {
      perTask = new Map<number, string>();
      CdpPassiveSniffer.liveAddresses.set(s.taskId, perTask);
    }
    for (const i of changed) {
      perTask.set(i, fresh[i]);
      logInfo(`旁听：清单刷新：第 ${i} 片地址已更新（存量→会话现行）`);
    }
  }

  /**
   * r547：取到清单正文后的处理入口（onLoadingFinished 的清单分支调）：
   * base64 正文先解码成文本，明文正文走 JSON 反转义（与抄片正文同一
   * 事实来源口径），再交 applyPlaylistRefresh。
   */
  private static onPlaylistBody(s: SniffSession, playlistUrl: string, msg: string): void {
    const rawBody: string = CdpPassiveSniffer.extractString(msg, 'body');
    if (rawBody.length === 0) {
      return;
    }
    let text: string = '';
    if (CdpPassiveSniffer.extractBool(msg, 'base64Encoded')) {
      const buf: ArrayBuffer = CdpPassiveSniffer.decodeBody(rawBody, true);
      text = new util.TextDecoder().decodeToString(new Uint8Array(buf));
    } else {
      text = CdpPassiveSniffer.unescapeJsonString(rawBody);
    }
    if (text.length > 0) {
      CdpPassiveSniffer.applyPlaylistRefresh(s, playlistUrl, text);
    }
  }

  /**
   * r547：落选 200 候选地址留痕——分片样响应没认下任何片、但状态 2xx
   * 且路径落在期望目录内时，按扫掠当前目标序号把其完整地址记为该片
   * 的候选现行地址。归属是推定（扫掠正逼播放器取目标片、目录内未认
   * 下的 2xx 响应最可能就是它），故拿不准一律不记：无扫掠目标、目标
   * 已抄、地址与登记地址相同、响应是清单本身，任一成立即跳过。候选
   * 只供补抓先试，试失败回现行/存量地址（见 HlsDownloader）。
   */
  private static noteCandidateAddress(s: SniffSession, url: string, status: number, mime: string): void {
    if (status < 200 || status >= 300) {
      return;
    }
    const target: number = s.sweepTarget;
    if (target < 0 || s.covered.has(target)) {
      return;
    }
    if (mime.toLowerCase().indexOf('mpegurl') >= 0) {
      return;
    }
    const pOnly: string = CdpPassiveSniffer.pathOnlyOf(url);
    if (pOnly.toLowerCase().endsWith('.m3u8')) {
      return;
    }
    const path: string = CdpPassiveSniffer.diagPathOf(url);
    if (s.diagExpectPathDir.length === 0 || path.indexOf(s.diagExpectPathDir) !== 0) {
      return;
    }
    const cur: string | undefined = s.segUriByIndex.get(target);
    if (cur !== undefined && cur === url) {
      return;
    }
    let perTask: Map<number, string> | undefined = CdpPassiveSniffer.candidateAddresses.get(s.taskId);
    if (!perTask) {
      perTask = new Map<number, string>();
      CdpPassiveSniffer.candidateAddresses.set(s.taskId, perTask);
    }
    perTask.set(target, url);
    if (!s.candidateNoted.has(target)) {
      s.candidateNoted.add(target);
      const u: string = url.length > 120 ? `${url.substring(0, 120)}…` : url;
      logInfo(`旁听：落选 200 响应记为第 ${target} 片候选现行地址（按扫掠当前目标归属）: ${u}`);
    }
  }

  /**
   * r525：分片身份键 = URL 的 pathname+search（自第一个路径斜杠起到结尾，
   * 含查询串）。建索引（清单 URI）与查索引（响应 URL）共用同一口径。
   * 无 scheme 的相对地址原样返回（清单 URI 入会话前已是绝对地址，此为兜底）。
   */
  private static pathKeyOf(url: string): string {
    const at: number = url.indexOf('/', url.indexOf('://') + 3);
    return at >= 0 ? url.substring(at) : url;
  }

  /** r546：去查询串的 pathname（容错索引用；建索引与查索引共用同一口径）。 */
  private static pathOnlyOf(url: string): string {
    const key: string = CdpPassiveSniffer.pathKeyOf(url);
    const q: number = key.indexOf('?');
    return q >= 0 ? key.substring(0, q) : key;
  }

  /**
   * r546：兄弟键 = 祖父目录 + '/' + 文件名（入参须为去查询串的 pathname）。
   * 与 r529 诊断兄弟表的差别：那张表键含查询串且先到先得、只供画像；
   * 这张表去查询串且只登记唯一键、供抄取认片。
   */
  private static siblingKeyOf(pathOnly: string): string {
    const slash: number = pathOnly.lastIndexOf('/');
    if (slash <= 0) {
      return '';
    }
    const dir: string = pathOnly.substring(0, slash);
    const parentSlash: number = dir.lastIndexOf('/');
    const grand: string = parentSlash >= 0 ? dir.substring(0, parentSlash) : '';
    return `${grand}/${pathOnly.substring(slash + 1)}`;
  }

  /** r553：目录部分（路径去掉文件名、不含主机；末尾带 '/'） */
  private static dirOf(url: string): string {
    const path: string = CdpPassiveSniffer.pathOnlyOf(url);
    const slash: number = path.lastIndexOf('/');
    return slash < 0 ? '' : path.substring(0, slash + 1);
  }

  /** r553：文件名干（去掉最后一个扩展名；扩展名须为 1–5 位字母数字
   * 才剥——jd60 类站点把分片伪装成 .txt/.woff2/.vtt 等随机扩展，
   * 同一片在清单与实播、两家主机间扩展名都可能不同，认片必须对
   * 扩展名免疫；无合规扩展名时整名即干） */
  private static stemOf(fileName: string): string {
    const dot: number = fileName.lastIndexOf('.');
    if (dot <= 0) {
      return fileName;
    }
    const ext: string = fileName.substring(dot + 1);
    if (ext.length >= 1 && ext.length <= 5 && /^[A-Za-z0-9]+$/.test(ext)) {
      return fileName.substring(0, dot);
    }
    return fileName;
  }

  /**
   * r553：把一段文本按 base64（标准与 URL-safe 两套字母表、容忍缺
   * 填充）尝试解码；解出字节必须全部落在可打印 ASCII（32–126）才
   * 返回解码串，否则返回空串（视作不可解码）。序号常被编码进文件
   * 名（如 jd60 的文件名干解码得「5d6186-v1690」），解不出或解出
   * 乱码一律不参与认片——防误认的第一道闸。
   */
  private static decodeB64Printable(text: string): string {
    let b64: string = '';
    let seenPad: boolean = false;
    for (let i: number = 0; i < text.length; i++) {
      const c: string = text.charAt(i);
      if (c === '=') {
        seenPad = true;
        continue;
      }
      if (seenPad) {
        return '';
      }
      const ok: boolean = (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
        (c >= '0' && c <= '9') || c === '+' || c === '/' || c === '-' || c === '_';
      if (!ok) {
        return '';
      }
      b64 += (c === '-' ? '+' : (c === '_' ? '/' : c));
    }
    if (b64.length < 4 || b64.length % 4 === 1) {
      return '';
    }
    const alpha: string = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
    const bytes: number[] = [];
    for (let i: number = 0; i < b64.length; i += 4) {
      const take: number = Math.min(4, b64.length - i);
      let n: number = 0;
      for (let j: number = 0; j < 4; j++) {
        const v: number = j < take ? alpha.indexOf(b64.charAt(i + j)) : 0;
        if (v < 0) {
          return '';
        }
        n = (n << 6) | v;
      }
      bytes.push((n >> 16) & 0xff);
      if (take >= 3) {
        bytes.push((n >> 8) & 0xff);
      }
      if (take >= 4) {
        bytes.push(n & 0xff);
      }
    }
    let out: string = '';
    for (let i: number = 0; i < bytes.length; i++) {
      const b: number = bytes[i];
      if (b < 32 || b > 126) {
        return '';
      }
      out += String.fromCharCode(b);
    }
    return out;
  }

  /** r553：序号文本候选——文件名干原样 + 其 base64 解码（可解码且
   * 与原样不同才加），去重返回 */
  private static claimTextsOf(fileName: string): string[] {
    const stem: string = CdpPassiveSniffer.stemOf(fileName);
    const texts: string[] = [stem];
    const decoded: string = CdpPassiveSniffer.decodeB64Printable(stem);
    if (decoded.length > 0 && decoded !== stem) {
      texts.push(decoded);
    }
    return texts;
  }

  /** r553：文本里的极大数字段（起止与数值）；极大段语义保证序号不
   * 会以子串形式误命中（如序号 54 不会命中「854」段） */
  private static digitRunsOf(text: string): DigitRun[] {
    const runs: DigitRun[] = [];
    let i: number = 0;
    while (i < text.length) {
      const c: string = text.charAt(i);
      if (c >= '0' && c <= '9') {
        let j: number = i;
        while (j < text.length) {
          const cj: string = text.charAt(j);
          if (cj < '0' || cj > '9') {
            break;
          }
          j++;
        }
        runs.push({ start: i, len: j - i, value: parseInt(text.substring(i, j), 10) });
        i = j;
      } else {
        i++;
      }
    }
    return runs;
  }

  /**
   * r553：为某个分片的已存地址构建序号认片签名。防误认约束（误认 =
   * 把别的片的正文写进这一片的位置，后果比落选严重，全程宁缺勿滥）：
   * 1. 每个文本候选里，值等于该分片序号的极大数字段必须恰好出现
   *    一次——零次说明序号没编码进这段文本、多次说明序号语义含混，
   *    都不建签名；
   * 2. 模板（序号段替换为 \u0001 后的整串）除序号外至少还剩 3 个字
   *    符——纯序号文件名（如「1690.ts」）模板无区分度，序号对上也
   *    可能只是巧合，不建；
   * 3. 认片时还要目录全等 + 模板全等 + 全场唯一命中（见
   *    onResponseReceived 的序号级），任一不满足即落选。
   */
  private static buildIndexClaimSigs(index: number, uri: string): IndexClaimSig[] {
    const dir: string = CdpPassiveSniffer.dirOf(uri);
    const pOnly: string = CdpPassiveSniffer.pathOnlyOf(uri);
    const fnSlash: number = pOnly.lastIndexOf('/');
    const fn: string = fnSlash >= 0 ? pOnly.substring(fnSlash + 1) : pOnly;
    const texts: string[] = CdpPassiveSniffer.claimTextsOf(fn);
    const sigs: IndexClaimSig[] = [];
    for (const text of texts) {
      const runs: DigitRun[] = CdpPassiveSniffer.digitRunsOf(text)
        .filter((r: DigitRun): boolean => r.value === index);
      if (runs.length !== 1) {
        continue;
      }
      const r: DigitRun = runs[0];
      const template: string = text.substring(0, r.start) + '\u0001' +
        text.substring(r.start + r.len);
      if (template.length - 1 < 3) {
        continue;
      }
      let dup: boolean = false;
      for (const sg of sigs) {
        if (sg.template === template) {
          dup = true;
          break;
        }
      }
      if (!dup) {
        sigs.push({ dir: dir, template: template });
      }
    }
    return sigs;
  }

  /**
   * r553：序号级认片——响应文件名按与建签名时同一套解析（干 + base64
   * 解码两个候选、极大数字段）现算模板：某个数字段的值 n 在签名表
   * 里有登记、且目录全等、且把该段替换成 \u0001 后的模板与签名模
   * 板全等，才记一次命中；全部候选扫完恰好命中一个序号才认下，
   * 零命中（解析不出/无签名）或多命中（歧义）一律落选。
   */
  private static matchByIndexClaim(s: SniffSession, url: string, respFileName: string): number | undefined {
    const respDir: string = CdpPassiveSniffer.dirOf(url);
    const texts: string[] = CdpPassiveSniffer.claimTextsOf(respFileName);
    const hits: Set<number> = new Set<number>();
    for (const text of texts) {
      const runs: DigitRun[] = CdpPassiveSniffer.digitRunsOf(text);
      for (const run of runs) {
        const sigs: IndexClaimSig[] | undefined = s.indexClaimByIndex.get(run.value);
        if (!sigs) {
          continue;
        }
        const respTemplate: string = text.substring(0, run.start) + '\u0001' +
          text.substring(run.start + run.len);
        for (const sig of sigs) {
          if (sig.dir === respDir && sig.template === respTemplate) {
            hits.add(run.value);
            break;
          }
        }
      }
    }
    if (hits.size !== 1) {
      return undefined;
    }
    let found: number | undefined = undefined;
    hits.forEach((v: number): void => {
      found = v;
    });
    return found;
  }

  private static diagPathOf(url: string): string {
    const at: number = url.indexOf('/', url.indexOf('://') + 3);
    return at >= 0 ? url.substring(at) : url;
  }

  /** 每条响应都过一遍：前 30 条记样本行，全部按 type 累计计数，最近 5 条留摘要。 */
  private static diagNoteResponse(s: SniffSession, url: string, type: string,
    status: number, mime: string): void {
    const t: string = type.length > 0 ? type : '?';
    const prev: number | undefined = s.diagTypeCounts.get(t);
    s.diagTypeCounts.set(t, (prev === undefined ? 0 : prev) + 1);
    const shortUrl: string = url.length > 60 ? `${url.substring(0, 60)}…` : url;
    s.diagRecent.push(`${t}/${status} ${shortUrl}`);
    if (s.diagRecent.length > 5) {
      s.diagRecent.shift();
    }
    if (s.diagSamples < CdpPassiveSniffer.DIAG_SAMPLE_MAX) {
      s.diagSamples++;
      const u: string = url.length > 120 ? `${url.substring(0, 120)}…` : url;
      logInfo(`旁听：响应样本 #${s.diagSamples} type=${t} status=${status} mime=${mime.length > 0 ? mime : '?'} url=${u}`);
    }
  }

  /**
   * URL 路径没对上任何待抄分片、但长得像分片（同期望主机名、或路径落在
   * 清单目录前缀下）时记落选原因：路径对不上，期望与实际都写明。r525 起
   * 匹配按路径、主机名不参与判定，此处不再有「主机名不一致」一类原因——
   * 主机名不同但路径对上的在 onResponseReceived 已按片认下并记提示行。
   * 既不同主机名又不同目录的（页面噪声：广告/埋点/封面等）不记，样本行已覆盖。
   */
  private static diagLogRejectUnmatched(s: SniffSession, url: string, type: string,
    status: number): void {
    if (s.diagRejects >= CdpPassiveSniffer.DIAG_REJECT_MAX) {
      return;
    }
    const host: string = CdpPassiveSniffer.diagHostOf(url);
    const path: string = CdpPassiveSniffer.diagPathOf(url);
    const sameHost: boolean = s.diagExpectHost.length > 0 && host === s.diagExpectHost;
    const sameDir: boolean = s.diagExpectPathDir.length > 0 &&
      path.indexOf(s.diagExpectPathDir) === 0;
    if (!sameHost && !sameDir) {
      return;
    }
    s.diagRejects++;
    const reason: string = `路径对不上任何待抄分片（实际路径 ${path}，期望目录 ${s.diagExpectPathDir}）`;
    const u: string = url.length > 120 ? `${url.substring(0, 120)}…` : url;
    logWarn(`旁听：分片样响应落选 #${s.diagRejects}：${reason}，type=${type.length > 0 ? type : '?'} status=${status} url=${u}`);
  }

  /** URL 对上了分片、但因状态不符/已覆盖被丢弃时记落选原因。 */
  private static diagLogRejectMatched(s: SniffSession, idx: number, reason: string): void {
    if (s.diagRejects >= CdpPassiveSniffer.DIAG_REJECT_MAX) {
      return;
    }
    s.diagRejects++;
    logWarn(`旁听：分片响应落选 #${s.diagRejects}（第 ${idx} 片）：${reason}`);
  }

  /** seek 后 10 秒仍无新抄取：把当时 buffered 与最近 5 条响应样本再记一行。 */
  private static async diagDumpStall(s: SniffSession, target: number): Promise<void> {
    let buf: string = '无控制权';
    if (s.controlReady && s.playerCtxId >= 0) {
      const expr: string = '(function(){try{var vs=document.querySelectorAll(\'video\');' +
        `var v=vs[${s.playerVideoIndex}]||vs[0];` +
        'if(!v){return \'novid\';}var bs=[];var b=v.buffered;' +
        'for(var i=0;i<b.length;i++){bs.push(Math.round(b.start(i))+\'-\'+Math.round(b.end(i)));}' +
        'return \'buf=[\'+bs.join(\',\')+\'] rs=\'+v.readyState+\' ns=\'+v.networkState+\' t=\'+Math.round(v.currentTime);' +
        '}catch(e){return \'err:\'+e.message;}})()';
      try {
        buf = await CdpPassiveSniffer.evaluateIn(s.playerCtxId, expr);
      } catch (e) {
        buf = '状态读取失败';
      }
    }
    if (!CdpPassiveSniffer.alive(s)) {
      return;
    }
    const recent: string = s.diagRecent.length > 0 ? s.diagRecent.join(' | ') : '无';
    logWarn(`旁听：seek 后 10 秒无新抄取（目标第 ${target} 片），播放器 ${buf}，最近响应样本：${recent}`);
  }

  // ---------------- r527/r529 诊断：请求画像探针（定位后整体拆除） ----------------

  /** 原生 http 栈不许应用设置的头（设了会被拒/改写）：复刻时跳过、只记名。 */
  private static readonly DIAG_FORBIDDEN_HEADERS: string[] =
    ['host', 'content-length', 'connection'];

  /**
   * 播放器（或页面任何代码）发出请求：只为 r527/r529 捕获第一个被匹配到的
   * 分片请求的完整请求头（精确未命中时再查兄弟变体表）。捕获前每条请求
   * 只做一次 URL 提取 + 路径查表（页面请求量大、开销须小）；捕获后恒空转
   * 返回。只暂存、不干预请求本身。
   */
  private static onRequestWillBeSent(data: string): void {
    const s: SniffSession | null = CdpPassiveSniffer.session;
    if (!s || s.ended || s.tornDown) {
      return;
    }
    const url: string = CdpPassiveSniffer.extractString(data, 'url');
    if (url.length === 0) {
      return;
    }
    const idx: number | undefined = s.urlToIndex.get(CdpPassiveSniffer.pathKeyOf(url));
    if (idx === undefined) {
      // r529 诊断：精确未命中——播放器可能在播兄弟变体（路径只差变体目录
      // 一段，missav 即此情形）。仅诊断捕获去认，抄取匹配与 r528 流量帧
      // 信号都不经这条路
      CdpPassiveSniffer.diagTryCaptureSibling(s, data, url);
      return;
    }
    // r528：请求阶段就记下发出匹配分片请求的 frameId（比响应阶段更早，
    // 候选复评能更快认出真播放器所在 frame）；与 r527 画像捕获互不影响，
    // 故排在下面的捕获早退之前
    const frameId: string = CdpPassiveSniffer.extractString(data, 'frameId');
    if (frameId.length > 0) {
      s.trafficFrames.add(frameId);
    }
    if (s.diagPlayerHeaders !== null) {
      return;
    }
    CdpPassiveSniffer.diagCapturePlayerHeaders(s, data, url, idx, false);
  }

  /**
   * r529：把一条播放器分片请求的头存为画像并当场点火探针电池（r527 时
   * 代挂在首片抄取之后，变体对不上时永远等不到——本轮解耦到捕获时刻）。
   * 解析失败只记警告、保持未捕获状态，等下一条分片请求再试（旧口径）。
   * sibling=true 表示这条请求走的是兄弟变体目录（与任务变体不同）。
   */
  private static diagCapturePlayerHeaders(s: SniffSession, data: string, url: string,
    idx: number, sibling: boolean): void {
    const pairs: DiagHeaderPair[] = CdpPassiveSniffer.parseFirstHeadersObject(data);
    if (pairs.length === 0) {
      logWarn('诊断：匹配到播放器分片请求但未解析出请求头（事件结构异常）');
      return;
    }
    s.diagPlayerHeaders = pairs;
    s.diagPlayerUrl = url;
    const names: string[] = [];
    for (const p of pairs) {
      names.push(p.name);
    }
    const variantDir: string = CdpPassiveSniffer.diagVariantDirOf(url);
    // 只记头名与个数：Cookie 等头的值绝不进日志（与 r514 纪律一致）
    if (sibling) {
      logInfo(`诊断：已捕获播放器分片请求头（兄弟变体 ${variantDir} 的第 ${idx} 片——与任务变体不同，仅作探针目标，共 ${pairs.length} 个：${names.join(', ')}）`);
    } else {
      logInfo(`诊断：已捕获播放器分片请求头（第 ${idx} 片，共 ${pairs.length} 个：${names.join(', ')}）`);
    }
    CdpPassiveSniffer.maybeStartDiagProbes(s, url, idx, variantDir);
  }

  /**
   * r529：精确路径未命中时的诊断兜底——把请求路径拆成「祖父目录/文件名」
   * 查兄弟变体表，命中即认作播放器在播的异变体分片请求，走同一套捕获。
   * 已捕获过则恒空转返回；祖父目录含主清单的高熵令牌段，同名文件撞车
   * 在无关请求上实际不可能发生。
   */
  private static diagTryCaptureSibling(s: SniffSession, data: string, url: string): void {
    if (s.diagPlayerHeaders !== null) {
      return;
    }
    const path: string = CdpPassiveSniffer.pathKeyOf(url);
    const slash: number = path.lastIndexOf('/');
    if (slash <= 0) {
      return;
    }
    const dir: string = path.substring(0, slash);
    const parentSlash: number = dir.lastIndexOf('/');
    const grand: string = parentSlash >= 0 ? dir.substring(0, parentSlash) : '';
    const idx: number | undefined =
      s.diagSiblingIndex.get(`${grand}/${path.substring(slash + 1)}`);
    if (idx === undefined) {
      return;
    }
    CdpPassiveSniffer.diagCapturePlayerHeaders(s, data, url, idx, true);
  }

  /** 取 URL 路径的变体目录段（如「842x480/」），探针触发日志判读用。 */
  private static diagVariantDirOf(url: string): string {
    const path: string = CdpPassiveSniffer.pathKeyOf(url);
    const lastSlash: number = path.lastIndexOf('/');
    if (lastSlash <= 0) {
      return '';
    }
    const prevSlash: number = path.lastIndexOf('/', lastSlash - 1);
    return path.substring(prevSlash + 1, lastSlash + 1);
  }

  /**
   * 从 CDP 事件原文里抠出第一个 "headers":{...} 对象并解析成名/值对
   * （括号配平 + 字符串转义感知；requestWillBeSent 里第一个 headers 就是
   * request.headers）。与本文件既有正则提取同一路数，不引 JSON 全量解析。
   */
  private static parseFirstHeadersObject(data: string): DiagHeaderPair[] {
    const out: DiagHeaderPair[] = [];
    const marker: string = '"headers":';
    const at: number = data.indexOf(marker);
    if (at < 0) {
      return out;
    }
    let i: number = at + marker.length;
    while (i < data.length && data.charAt(i) !== '{') {
      i++;
    }
    if (i >= data.length) {
      return out;
    }
    let depth: number = 0;
    let inStr: boolean = false;
    let esc: boolean = false;
    let end: number = -1;
    for (let j: number = i; j < data.length; j++) {
      const ch: string = data.charAt(j);
      if (inStr) {
        if (esc) {
          esc = false;
        } else if (ch === '\\') {
          esc = true;
        } else if (ch === '"') {
          inStr = false;
        }
        continue;
      }
      if (ch === '"') {
        inStr = true;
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
      return out;
    }
    const objText: string = data.substring(i, end + 1);
    const pairRe: RegExp = /"((?:[^"\\]|\\.)*)"\s*:\s*"((?:[^"\\]|\\.)*)"/g;
    let m: RegExpExecArray | null;
    while ((m = pairRe.exec(objText)) !== null) {
      const name: string = CdpPassiveSniffer.unescapeJsonString(m[1]);
      const value: string = CdpPassiveSniffer.unescapeJsonString(m[2]);
      if (name.length > 0) {
        out.push({ name: name, value: value });
      }
    }
    return out;
  }

  /**
   * r529：画像捕获成功那一刻点火探针电池（内部守卫保证每会话只跑一次）。
   * 目标 = 刚捕获到的那条播放器请求地址——可能是兄弟变体的分片，同为
   * 门禁后的分片，判别效力与任务变体的那片等价。电池异步跑，不阻塞
   * 抄取/结算/扫掠，也不动会话状态。
   */
  private static maybeStartDiagProbes(s: SniffSession, targetUrl: string,
    segIdx: number, variantDir: string): void {
    if (s.diagProbesStarted) {
      return;
    }
    // 探针降频：同任务已有新鲜结论（5 分钟内）时新会话不再重跑
    // P0-P7 电池——补片逐片重建会话时每轮重跑是纯开销且结论恒同
    // （2026-12-14 09:46-09:48 七轮同结论）。结论过期后照常重跑，
    // 接管判死后的复活判读（r552，须新结论晚于判死）只是最多延后
    // 到结论满 5 分钟，不被永久堵死。画像捕获本身照常（会话内用）。
    const verdictAt: number = CdpPassiveSniffer.verdictTimes.get(s.taskId) ?? 0;
    const verdictAgeMs: number = Date.now() - verdictAt;
    if (verdictAt > 0 && verdictAgeMs < 5 * 60 * 1000 &&
      CdpPassiveSniffer.verdicts.has(s.taskId)) {
      s.diagProbesStarted = true;
      const v: DiagTakeoverVerdict | undefined =
        CdpPassiveSniffer.verdicts.get(s.taskId);
      logInfo(`诊断：探针电池跳过——任务已有 ${Math.round(verdictAgeMs / 1000)} 秒前的结论` +
        `（P1=${v ? v.p1Status : '?'} P7=${v ? v.p7Status : '?'}），5 分钟内不重跑`);
      return;
    }
    const captured: DiagHeaderPair[] | null = s.diagPlayerHeaders;
    if (captured === null || captured.length === 0 || targetUrl.length === 0) {
      return;
    }
    s.diagProbesStarted = true;
    const p0: Record<string, string> = s.diagP0Headers;
    const shortUrl: string = targetUrl.length > 100 ? `${targetUrl.substring(0, 100)}…` : targetUrl;
    logInfo(`诊断：探针电池启动（目标=捕获到的播放器请求：第 ${segIdx} 片，变体目录 ${variantDir.length > 0 ? variantDir : '?'}，${shortUrl}，P0 基线头 ${Object.keys(p0).length} 个）`);
    CdpPassiveSniffer.runDiagProbes(s, targetUrl, segIdx, captured, p0).catch((e: Error) => {
      logWarn(`诊断：探针电池异常中断: ${e.message}`);
    });
  }

  /** 电池本体：P0–P7 串行跑（每个等上一个结束），单个失败只记日志、不中断。 */
  private static async runDiagProbes(s: SniffSession, url: string, segIdx: number,
    captured: DiagHeaderPair[], p0: Record<string, string>): Promise<void> {
    const results: string[] = [];
    // P0 基线：现行会话头（UA+Referer+Cookie）——预期 403，作对照
    if (Object.keys(p0).length > 0) {
      const r0: string = await CdpPassiveSniffer.runDiagProbe('P0 基线（现行会话头）', url, p0);
      results.push(`P0=${r0}`);
    } else {
      logWarn('诊断：P0 跳过（未拿到现行会话头快照）');
      results.push('P0=跳过');
    }
    // P1 全量复刻：播放器请求头逐字全带
    const p1: Record<string, string> = CdpPassiveSniffer.diagRecordFrom(captured, 'all');
    const r1: string = await CdpPassiveSniffer.runDiagProbe('P1 全量复刻（播放器请求头全带）', url, p1);
    results.push(`P1=${r1}`);
    // P2 = P1 去掉 Cookie
    const p2: Record<string, string> = CdpPassiveSniffer.diagRecordFrom(captured, 'noCookie');
    const r2: string = await CdpPassiveSniffer.runDiagProbe('P2 全量去 Cookie', url, p2);
    results.push(`P2=${r2}`);
    // P3 = P1 去掉全部 Sec-Fetch-* 头
    const p3: Record<string, string> = CdpPassiveSniffer.diagRecordFrom(captured, 'noSecFetch');
    const r3: string = await CdpPassiveSniffer.runDiagProbe('P3 全量去 Sec-Fetch-*', url, p3);
    results.push(`P3=${r3}`);
    // P4 = P1 去掉全部 sec-ch-ua* 头
    const p4: Record<string, string> = CdpPassiveSniffer.diagRecordFrom(captured, 'noSecChUa');
    const r4: string = await CdpPassiveSniffer.runDiagProbe('P4 全量去 sec-ch-ua*', url, p4);
    results.push(`P4=${r4}`);
    // P5 = P0 只加 Sec-Fetch 三件套（按播放器实际值）
    const p5: Record<string, string> = {};
    for (const key of Object.keys(p0)) {
      p5[key] = p0[key];
    }
    for (const p of captured) {
      const lower: string = p.name.toLowerCase();
      if (lower === 'sec-fetch-dest' || lower === 'sec-fetch-mode' || lower === 'sec-fetch-site') {
        p5[p.name] = p.value;
      }
    }
    const r5: string = await CdpPassiveSniffer.runDiagProbe('P5 基线+Sec-Fetch 三件套（播放器实际值）', url, p5);
    results.push(`P5=${r5}`);
    // P6 1DM+ 配方（r529 新增）：任务 UA + 极简头表 + 探针执行时刻现读的
    // Cookie——1DM+ 18.2 反编译实证的头构建器口径（它每请求现读
    // CookieManager）。现读拿不到/为空时退 P0 存量 Cookie 并记日志注明
    const p6: Record<string, string> = {};
    const p6Ua: string | undefined = p0['User-Agent'];
    if (p6Ua !== undefined && p6Ua.length > 0) {
      p6['User-Agent'] = p6Ua;
    }
    p6['Accept'] = '*/*';
    p6['Accept-Encoding'] = 'identity';
    p6['Pragma'] = 'no-cache';
    p6['Cache-Control'] = 'no-cache, no-store, must-revalidate';
    const referer: string = s.pageReferer;
    if (referer.length > 0) {
      p6['Referer'] = referer;
      const origin: string = CdpPassiveSniffer.diagOriginOf(referer);
      if (origin.length > 0) {
        p6['Origin'] = origin;
      }
    }
    let freshCookie: string = '';
    let freshErr: string = '';
    try {
      freshCookie = webview.WebCookieManager.fetchCookieSync(url);
    } catch (e) {
      freshErr = (e as Error).message;
    }
    if (freshCookie.length > 0) {
      p6['Cookie'] = freshCookie;
    } else {
      const storedCookie: string | undefined = p0['Cookie'];
      const freshWhy: string = freshErr.length > 0 ? `现读不可用（${freshErr}）` : '现读为空';
      if (storedCookie !== undefined && storedCookie.length > 0) {
        p6['Cookie'] = storedCookie;
        logInfo(`诊断：P6 Cookie ${freshWhy}，用 P0 存量`);
      } else {
        logWarn(`诊断：P6 Cookie ${freshWhy}且无存量，P6 不带 Cookie`);
      }
    }
    const r6: string = await CdpPassiveSniffer.runDiagProbe('P6 1DM+ 配方（极简头表+现读 Cookie）', url, p6);
    results.push(`P6=${r6}`);
    // P7 指纹探针（r530 新增）：换传输层——Go+uTLS Chrome 指纹直取同一
    // 条 URL（头口径与播放器 wire 一致：UA+Referer+Cookie 存量），判别
    // 门禁认的是不是 TLS 指纹本身
    const r7: string = await CdpPassiveSniffer.runDiagProbeUtls(url, captured, p0);
    results.push(`P7=${r7}`);
    logInfo(`诊断汇总：${results.join(' ')}（目标分片第 ${segIdx} 片）`);
    // r539：结论落账——P1 头表与 P7 配方原样存下，HlsDownloader 在批次
    // 边界凭状态码决定直拉接管（P7 优先、其次 P1），接管请求与探针
    // 逐项同口径，不另拼一套头。电池异常中断时走不到这里（无结论 =
    // 不接管，纯旁听，与旧行为一致）。
    const verdict: DiagTakeoverVerdict = {
      p1Status: CdpPassiveSniffer.diagStatusOf(r1),
      p7Status: CdpPassiveSniffer.diagStatusOf(r7),
      playerHeaders: p1,
      utlsUa: CdpPassiveSniffer.diagCapturedValue(captured, 'user-agent'),
      utlsReferer: CdpPassiveSniffer.diagCapturedValue(captured, 'referer'),
      utlsCookie: p0['Cookie'] === undefined ? '' : p0['Cookie'],
      probeSegIndex: segIdx,
      // r564：url 即捕获到的播放器分片请求地址——其主机是播放器实际
      // 取片主机，探针 P1/P7 也打在它上面；清单主机取会话期望值。
      // 两者交给 HlsDownloader 决定接管是否改打播放器主机。
      playerHost: CdpPassiveSniffer.diagHostOf(url).toLowerCase(),
      playlistHost: s.diagExpectHost.toLowerCase()
    };
    s.diagVerdict = verdict;
    CdpPassiveSniffer.verdicts.set(s.taskId, verdict);
    CdpPassiveSniffer.verdictTimes.set(s.taskId, Date.now());
    logInfo(`诊断：探针结论已存（P1=${verdict.p1Status} P7=${verdict.p7Status}），供直拉接管判读`);
    // r555：host 门控资格只认探针实证——普通配置档（P0 基线，跑了才
    // 算；P5 基线+Sec-Fetch；P6 极简头+现读 Cookie）齐 403、且播放器
    // 配方（P1 全量复刻或 P7 uTLS 指纹）有一条 2xx，才把探针目标的
    // host 记为「已确认」浏览器门（BrowserGateHosts）。这正是 jd60
    // 当初的证据形态：普通路线全灭、只有浏览器配方/指纹能过。对照
    // 组：令牌/会话类站点（个别片双 403、普通档探针能过）在此天然
    // 不构成实证——普通档任一非 403 即否决，host 永不打标、其任务
    // 全程直通。r539–r554 的任务级打标沉淀 host 标自此废止（见
    // HlsDownloader.markBrowserOnlyTask 的 r555 注）。
    const p0Status: number = results[0] === 'P0=跳过' ? -1 :
      CdpPassiveSniffer.diagStatusOf(results[0].substring(3));
    const p5Status: number = CdpPassiveSniffer.diagStatusOf(r5);
    const p6Status: number = CdpPassiveSniffer.diagStatusOf(r6);
    const plainAll403: boolean = p5Status === 403 && p6Status === 403 &&
      (p0Status === -1 || p0Status === 403);
    const recipePassed: boolean =
      (verdict.p1Status >= 200 && verdict.p1Status < 300) ||
      (verdict.p7Status >= 200 && verdict.p7Status < 300);
    if (plainAll403 && recipePassed) {
      BrowserGateHosts.markUrl(url);
    } else {
      logInfo(`诊断：探针未构成门控实证（P0=${p0Status === -1 ? '跳过' : p0Status} P5=${p5Status} P6=${p6Status}，须普通档齐 403 且 P1/P7 有一过），host 不打标`);
    }
  }

  /** r539：探针结果串（"200" / "异常<code>"）→ 状态码（异常记 0）。 */
  private static diagStatusOf(result: string): number {
    const n: number = parseInt(result, 10);
    return isNaN(n) ? 0 : n;
  }

  /** r539：从捕获头里按小写名取一条（取不到回空串）。 */
  private static diagCapturedValue(captured: DiagHeaderPair[], lowerName: string): string {
    for (const p of captured) {
      if (p.name.toLowerCase() === lowerName) {
        return p.value;
      }
    }
    return '';
  }

  /** 由页面 URL 派生 Origin（scheme://host[:port]），P6 配方用。 */
  private static diagOriginOf(url: string): string {
    const m: RegExpExecArray | null = /^(https?:\/\/[^\/]+)/.exec(url);
    return m ? m[1] : '';
  }

  /**
   * 把捕获的播放器请求头按模式拼成探针用的头表：all=全带、noCookie=去
   * Cookie、noSecFetch=去全部 Sec-Fetch-*、noSecChUa=去全部 sec-ch-ua*。
   * 原生栈不许设的头（Host/Content-Length/Connection）各模式一律跳过
   * （P1 系共同底座、不构成变量差异），跳过名单在 all 模式记一行。
   */
  private static diagRecordFrom(pairs: DiagHeaderPair[], mode: string): Record<string, string> {
    const out: Record<string, string> = {};
    const skipped: string[] = [];
    for (const p of pairs) {
      const lower: string = p.name.toLowerCase();
      if (CdpPassiveSniffer.DIAG_FORBIDDEN_HEADERS.indexOf(lower) >= 0) {
        skipped.push(p.name);
        continue;
      }
      if (mode === 'noCookie' && lower === 'cookie') {
        continue;
      }
      if (mode === 'noSecFetch' && lower.indexOf('sec-fetch-') === 0) {
        continue;
      }
      if (mode === 'noSecChUa' && lower.indexOf('sec-ch-ua') === 0) {
        continue;
      }
      out[p.name] = p.value;
    }
    if (mode === 'all' && skipped.length > 0) {
      logInfo(`诊断：复刻时跳过原生栈不许设的头：${skipped.join(', ')}`);
    }
    return out;
  }

  /** 发一个探针 GET：回状态码串（异常回「异常<code>」），成败都打一行「诊断」日志。 */
  private static async runDiagProbe(name: string, url: string,
    headers: Record<string, string>): Promise<string> {
    const req: http.HttpRequest = http.createHttp();
    try {
      const resp: http.HttpResponse = await req.request(url, {
        method: http.RequestMethod.GET,
        header: headers,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: 10000,
        readTimeout: 20000,
        usingCache: false
      });
      let bytes: number = -1;
      try {
        const buf: ArrayBuffer = resp.result as ArrayBuffer;
        if (buf) {
          bytes = buf.byteLength;
        }
      } catch (e2) {
        bytes = -1;
      }
      logInfo(`诊断：${name} -> HTTP ${resp.responseCode}，${bytes} 字节`);
      return `${resp.responseCode}`;
    } catch (e) {
      const err: BusinessError = e as BusinessError;
      logWarn(`诊断：${name} -> 异常 code=${err.code}: ${err.message}`);
      return `异常${err.code}`;
    } finally {
      req.destroy();
    }
  }

  /**
   * r530：P7 指纹探针——不走原生 http 栈，经 UtlsProbeBridge（动态
   * import，加载失败只记本探针异常）调 libfetcher.so（Go+uTLS、
   * Chrome_152 指纹）对同一条分片 URL 直取：UA/Referer 用捕获到的
   * 播放器请求实际值，Cookie 用 P0 存量（可空）。桥 resolve 的是多行
   * 键值文本，这里只抠 STATUS/ERROR/BODY_BYTES 判读：STATUS>0 回状态
   * 码串并打「-> HTTP <码>」行；STATUS=0 或无 STATUS 行（桥/libfetcher
   * 加载失败时文本以 ERROR: 开头）回「异常0」并把 ERROR 原文打进日志。
   */
  private static async runDiagProbeUtls(url: string, captured: DiagHeaderPair[],
    p0: Record<string, string>): Promise<string> {
    let ua: string = '';
    let referer: string = '';
    for (const p of captured) {
      const lower: string = p.name.toLowerCase();
      if (lower === 'user-agent') {
        ua = p.value;
      } else if (lower === 'referer') {
        referer = p.value;
      }
    }
    const storedCookie: string | undefined = p0['Cookie'];
    try {
      const bridge: typeof import('./UtlsProbeBridge') = await import('./UtlsProbeBridge');
      const text: string = await bridge.utlsFetchText(url, referer,
        storedCookie === undefined ? '' : storedCookie, ua);
      const statusMatch: RegExpExecArray | null = /^STATUS: (\d+)$/m.exec(text);
      const status: number = statusMatch ? parseInt(statusMatch[1], 10) : -1;
      if (status > 0) {
        const bytesMatch: RegExpExecArray | null = /^BODY_BYTES: (\d+)$/m.exec(text);
        logInfo(`诊断：P7 指纹探针（uTLS-Chrome） -> HTTP ${status}，${bytesMatch ? bytesMatch[1] : '?'} 字节`);
        return `${status}`;
      }
      const errMatch: RegExpExecArray | null = /^ERROR: (.*)$/m.exec(text);
      const errText: string = errMatch ? errMatch[1] :
        (status === 0 ? '传输失败（结果文本无 ERROR 行）' : '结果文本无 STATUS 行');
      logWarn(`诊断：P7 指纹探针（uTLS-Chrome） -> 异常: ${errText}`);
      return '异常0';
    } catch (e) {
      const err: BusinessError = e as BusinessError;
      logWarn(`诊断：P7 指纹探针（uTLS-Chrome） -> 异常 code=${err.code}: ${err.message}`);
      return `异常${err.code}`;
    }
  }

  // ---------------- 播放器控制（Runtime 上下文） ----------------

  private static onContextCreated(data: string): void {
    const s: SniffSession | null = CdpPassiveSniffer.session;
    if (!s) {
      return;
    }
    const m: RegExpExecArray | null = /"context":\{"id":(\d+),"origin":"((?:[^"\\]|\\.)*)"/.exec(data);
    if (!m) {
      return;
    }
    const id: number = parseInt(m[1], 10);
    if (!isNaN(id)) {
      // r528：auxData.frameId 一并登记——与 Network 事件的 frameId 对上后，
      // 就知道哪个 frame 在发分片（候选打分最强信号）；事件里没有时为空串，
      // 打分自动退回 duration/buffered 口径，不构成硬依赖
      const fm: RegExpExecArray | null = /"auxData":\{[^}]*"frameId":"([^"]+)"/.exec(data);
      s.contexts.set(id, { id, origin: m[2], frameId: fm ? fm[1] : '' });
    }
  }

  private static onContextDestroyed(data: string): void {
    const s: SniffSession | null = CdpPassiveSniffer.session;
    if (!s) {
      return;
    }
    const m: RegExpExecArray | null = /"executionContextId":(\d+)/.exec(data);
    if (!m) {
      return;
    }
    const id: number = parseInt(m[1], 10);
    s.contexts.delete(id);
    if (s.playerCtxId === id) {
      s.playerCtxId = -1;
      s.controlReady = false;
      logWarn('旁听：播放器上下文已销毁（页面可能已跳转），转纯被动监听');
    }
  }

  /** 在指定上下文里跑一段 JS，取字符串返回值；异常抛原文。 */
  private static async evaluateIn(ctxId: number, expr: string): Promise<string> {
    const params: string = '{"expression":' + JSON.stringify(expr) +
      ',"contextId":' + ctxId + ',"returnByValue":true,"awaitPromise":true}';
    const msg: string = await CdpPassiveSniffer.sendCommand('Runtime.evaluate', params);
    if (msg.indexOf('"exceptionDetails"') >= 0) {
      const text: string = CdpPassiveSniffer.extractString(msg, 'text');
      throw new Error(text.length > 0 ? text : 'evaluate 异常');
    }
    return CdpPassiveSniffer.extractString(msg, 'value');
  }

  /**
   * r528：等上下文登记表非空；为空时走 r525 自愈（Runtime.disable→enable
   * 逼浏览器重播在存上下文的 created 事件）。发现（discoverPlayer）与
   * 持续复评（reEvaluate）共用。
   */
  private static async ensureContexts(s: SniffSession): Promise<void> {
    // 等上下文事件到齐（Runtime.enable 后已有上下文会补发 created 事件）
    const waitEnd: number = Date.now() + 3000;
    while (CdpPassiveSniffer.alive(s) && s.contexts.size === 0 && Date.now() < waitEnd) {
      await CdpPassiveSniffer.sleepMs(300);
    }
    if (!CdpPassiveSniffer.alive(s)) {
      return;
    }
    if (s.contexts.size === 0) {
      // r525 兜底：登记表为空可能是在存上下文的 created 事件已丢（导航
      // 竞速/重载清理误伤等）——事件不会自发补来，干等只会恒 0。补发一次
      // Runtime.disable→enable，逼浏览器把全部在存上下文的 created 事件
      // 重播一遍，登记表即可自愈。每轮 discover 至多补发一次，不空转。
      logWarn('旁听：上下文登记表为空，补发 Runtime.enable 重播在存上下文');
      try {
        await CdpPassiveSniffer.sendCommand('Runtime.disable', '');
      } catch (e) {
        // disable 失败不阻塞：紧接着的 enable 仍可能触发重播
      }
      if (!CdpPassiveSniffer.alive(s)) {
        return;
      }
      // disable 会让浏览器侧清空登记：本地表同步清掉，免得重播前的旧
      // 条目（若有残留）与新事件混杂（走到这里时表本就为空，此为防御）
      s.contexts.clear();
      try {
        await CdpPassiveSniffer.sendCommand('Runtime.enable', '');
        logInfo('旁听：Runtime 重播已触发，等待上下文重新登记');
      } catch (e) {
        logWarn(`旁听：Runtime 重播失败（仅被动监听）：${(e as Error).message}`);
        return;
      }
      const replayEnd: number = Date.now() + 2000;
      while (CdpPassiveSniffer.alive(s) && s.contexts.size === 0 && Date.now() < replayEnd) {
        await CdpPassiveSniffer.sleepMs(300);
      }
      if (!CdpPassiveSniffer.alive(s)) {
        return;
      }
    }
  }

  /** r528 候选探测表达式：取该帧内时长最长的 video，报其全套发现信号。 */
  private static probeExpr(): string {
    return '(function(){try{var vs=document.querySelectorAll(\'video\');' +
      'if(!vs||vs.length===0){return \'novid\';}' +
      'var bi=0,bd=-1;for(var i=0;i<vs.length;i++){var d=0;try{d=vs[i].duration||0;}catch(e){}' +
      'if(d>bd){bd=d;bi=i;}}' +
      'var v=vs[bi];var bn=0;try{if(v.buffered&&v.buffered.length>0){bn=1;}}catch(e){}' +
      'return \'vid:\'+vs.length+\':dur=\'+(Math.round((v.duration||0)*10)/10)+\':rs=\'+(v.readyState||0)' +
      '+\':\'+(v.paused?\'paused\':\'playing\')+\':buf=\'+bn+\':idx=\'+bi;' +
      '}catch(e){return \'err:\'+e.message;}})()';
  }

  /** 把一帧的探测返回串解析成候选（无 video/异常返回 null）。 */
  private static parseProbeResult(c: CtxInfo, r: string, hasTraffic: boolean): PlayerCandidate | null {
    if (!r.startsWith('vid:')) {
      return null;
    }
    const num = (re: RegExp): number => {
      const m: RegExpExecArray | null = re.exec(r);
      return m ? parseFloat(m[1]) : 0;
    };
    const cand: PlayerCandidate = {
      ctxId: c.id,
      origin: c.origin,
      frameId: c.frameId,
      videoCount: Math.round(num(/^vid:(\d+)/)),
      videoIndex: Math.round(num(/:idx=(\d+)/)),
      duration: num(/:dur=([0-9.]+)/),
      readyState: Math.round(num(/:rs=(\d+)/)),
      paused: r.indexOf(':paused') >= 0,
      bufferedNonEmpty: /:buf=1/.test(r),
      hasTraffic: hasTraffic,
      score: 0
    };
    return cand;
  }

  /**
   * r528 候选打分（见文件头 r528 段）：已发匹配分片流量的 frame 最强
   * （+1000），duration>0 次之（+100），buffered 非空 +30，readyState
   * 每级 +5，在播 +5。被判抓错过的候选 −500，但它若已长出 duration 或
   * 已有流量（半载入页面上晚熟的真播放器）不罚，复评可重新选中。
   */
  private static scoreCandidate(s: SniffSession, c: PlayerCandidate): number {
    let score: number = 0;
    if (c.hasTraffic) {
      score += 1000;
    }
    if (c.duration > 0) {
      score += 100;
    }
    if (c.bufferedNonEmpty) {
      score += 30;
    }
    score += c.readyState * 5;
    if (!c.paused) {
      score += 5;
    }
    if (s.triedWrong.has(c.ctxId) && !c.hasTraffic && c.duration <= 0) {
      score -= 500;
    }
    return score;
  }

  /**
   * r528：枚举全部含 video 的上下文，逐个采集发现信号、打分排序、逐
   * 候选打一行判读日志，结果存 s.candidates 并返回（得分降序）。同分
   * 时沿用旧启发序（疑似 embed 域在前、页面域最后）作平局裁决，保证
   * jd60 一类单播放器场景的选中结果与旧口径一致。
   * r531：全零平局（所有候选都未就绪）时改源页同源候选优先——旧序把
   * 页面域排最后，全零时先抓中的总是第三方广告组件（r530 真机），而
   * 此时谁都没就绪、优先控制来源页自己的 video 才是对的赌法；非零
   * 平局仍沿用旧序，dur 大的真播放器靠分数碾压、不受影响。
   */
  private static async probeCandidates(s: SniffSession): Promise<PlayerCandidate[]> {
    let pageOrigin: string = '';
    const originMatch: RegExpExecArray | null = /^https?:\/\/[^\/]+/.exec(s.pageReferer);
    if (originMatch) {
      pageOrigin = originMatch[0];
    }
    const ctxs: CtxInfo[] = [];
    s.contexts.forEach((c: CtxInfo) => {
      if (c.origin.startsWith('http')) {
        ctxs.push(c);
      }
    });
    s.lastProbeCtxCount = ctxs.length;
    const out: PlayerCandidate[] = [];
    for (const c of ctxs) {
      if (!CdpPassiveSniffer.alive(s)) {
        break;
      }
      let r: string = '';
      try {
        r = await CdpPassiveSniffer.evaluateIn(c.id, CdpPassiveSniffer.probeExpr());
      } catch (e) {
        continue;
      }
      const hasTraffic: boolean = c.frameId.length > 0 && s.trafficFrames.has(c.frameId);
      const cand: PlayerCandidate | null = CdpPassiveSniffer.parseProbeResult(c, r, hasTraffic);
      if (cand === null) {
        continue;
      }
      cand.score = CdpPassiveSniffer.scoreCandidate(s, cand);
      out.push(cand);
    }
    const rank = (c: PlayerCandidate): number => {
      // r531：全零平局时源页同源候选最优先（返回值仅在同分时被比较；
      // 非零候选走下面旧序，三者的相对次序与旧口径完全一致）
      if (c.score === 0 && pageOrigin.length > 0 && c.origin === pageOrigin) {
        return 0;
      }
      if (c.origin.indexOf('sadie') >= 0 || c.origin.indexOf('embed') >= 0) {
        return 1;
      }
      if (pageOrigin.length > 0 && c.origin === pageOrigin) {
        return 3;
      }
      return 2;
    };
    out.sort((a: PlayerCandidate, b: PlayerCandidate): number => {
      if (b.score !== a.score) {
        return b.score - a.score;
      }
      const rk: number = rank(a) - rank(b);
      if (rk !== 0) {
        return rk;
      }
      return a.ctxId - b.ctxId;
    });
    s.candidates = out;
    for (let i: number = 0; i < out.length; i++) {
      const c: PlayerCandidate = out[i];
      logInfo(`旁听：候选 #${i + 1} origin=${c.origin} dur=${c.duration} rs=${c.readyState} buf=${c.bufferedNonEmpty ? '有' : '无'} ${c.paused ? 'paused' : 'playing'} 流量=${c.hasTraffic ? '有' : '无'} 得分=${c.score}`);
    }
    return out;
  }

  /**
   * r528：把候选设为当前受控播放器。选中时刻与当时的 matchedResponses
   * 一并记下——抓错宽限判定要拿它们对照（宽限内有无新匹配响应）。
   */
  private static applySelection(s: SniffSession, cand: PlayerCandidate, why: string): void {
    s.playerCtxId = cand.ctxId;
    s.playerOrigin = cand.origin;
    s.playerVideoIndex = cand.videoIndex;
    s.controlReady = true;
    s.candidateSelectedAt = Date.now();
    s.candidateTrafficAtSelect = s.matchedResponses;
    if (why === '定位') {
      logInfo(`旁听：播放器已定位（origin=${cand.origin}，候选 ${s.candidates.length} 个中得分最高 ${cand.score}，vid:${cand.videoCount}:dur=${cand.duration}:${cand.paused ? 'paused' : 'playing'}）`);
    } else {
      logInfo(`旁听：播放器已切换（${why}，origin=${cand.origin}，得分 ${cand.score}）`);
    }
  }

  /** r528：当前选中候选在最近候选表里的条目（表已刷新/上下文已销毁时为 null）。 */
  private static selectedCandidate(s: SniffSession): PlayerCandidate | null {
    for (const c of s.candidates) {
      if (c.ctxId === s.playerCtxId) {
        return c;
      }
    }
    return null;
  }

  private static wrongTargetGraceMs(s: SniffSession): number {
    return s.halfLoaded ? CdpPassiveSniffer.WRONG_TARGET_GRACE_HALF_MS :
      CdpPassiveSniffer.WRONG_TARGET_GRACE_MS;
  }

  private static reevalIntervalMs(s: SniffSession): number {
    return s.halfLoaded ? CdpPassiveSniffer.REEVAL_HALF_MS : CdpPassiveSniffer.REEVAL_MS;
  }

  /**
   * r531：候选是否已就绪——有元数据时长（播放器已挂源）、或其 frame
   * 已发出分片请求（r528 流量信号）、或已向清单主机发过请求（播放器
   * 脚本已在工作、清单已拉到）。三者皆无 = 播放器根本没初始化。
   */
  private static candidateReady(s: SniffSession, c: PlayerCandidate): boolean {
    if (c.duration > 0 || c.hasTraffic) {
      return true;
    }
    return c.frameId.length > 0 && s.playlistHostFrames.has(c.frameId);
  }

  /** r531：候选表里得分最高的已就绪候选（表已按得分降序，首个即是）。 */
  private static firstReadyCandidate(s: SniffSession): PlayerCandidate | null {
    for (const c of s.candidates) {
      if (CdpPassiveSniffer.candidateReady(s, c)) {
        return c;
      }
    }
    return null;
  }

  /**
   * r531 唤醒表达式：在候选帧内对最佳 video 做 scrollIntoView + 静音
   * play()（唤醒可能因不可见/未进入视口而被播放器脚本推迟初始化的
   * 播放器），并回读可见性/网络/就绪/时长供等待判读行与就绪复核。
   * 无源时 play() 的拒绝已 catch，无害。
   */
  private static wakeExpr(videoIndex: number): string {
    return '(function(){try{var vs=document.querySelectorAll(\'video\');' +
      `var v=vs[${videoIndex}]||vs[0];` +
      'if(!v){return \'novid\';}' +
      'try{v.scrollIntoView();}catch(e){}' +
      'v.muted=true;try{var p=v.play();if(p&&p.catch){p.catch(function(e){});}}catch(e){}' +
      'return \'vis=\'+(document.visibilityState||\'?\')+\':ns=\'+(v.networkState||0)' +
      '+\':rs=\'+(v.readyState||0)+\':dur=\'+(Math.round((v.duration||0)*10)/10);' +
      '}catch(e){return \'err:\'+e.message;}})()';
  }

  /**
   * r531 等待播放器就绪：发现时全部候选未就绪（duration 均为 0、无
   * 分片流量、无清单主机请求）时进入——此时锁死任一候选开扫都是赌
   * （r530 真机：全零平局抓中广告 video、抓错切换换到的真播放器仍未
   * 初始化，会话在三振里耗死）。等待期内不扫掠、不计三振、不判抓错，
   * 只按复评周期重枚举 + 对最优候选做唤醒（见 wakeExpr）；任一候选
   * 就绪或本会话已抄到片（播放器自行开工）立即转入正常起播扫掠；
   * 等待过半仍无任何清单主机请求（播放器脚本多半没跑起来）时重载
   * 宿主页一次（清理口径同 r521 解死结：全部前置到重载之前）再继续
   * 等；到上限仍无就绪则返回，调用方按既有口径继续（抓错/解死结/
   * 三振/无控制权收尾都不变）。
   */
  private static async waitForPlayerReady(s: SniffSession): Promise<void> {
    const limitMs: number = s.halfLoaded ? CdpPassiveSniffer.WAIT_READY_HALF_MS :
      CdpPassiveSniffer.WAIT_READY_MS;
    const limitSec: number = Math.round(limitMs / 1000);
    const startedAt: number = Date.now();
    const halfAt: number = startedAt + (s.halfLoaded ?
      CdpPassiveSniffer.WAIT_RELOAD_AT_HALF_MS : CdpPassiveSniffer.WAIT_RELOAD_AT_MS);
    let reloadUsed: boolean = false;
    logWarn(`旁听：等待播放器就绪（全部候选未就绪：dur 均为 0 且无匹配流量；上限 ${limitSec} 秒${s.halfLoaded ? '，半载入放宽' : ''}，等待期内不计跳播无收获、不判抓错）`);
    while (CdpPassiveSniffer.alive(s) && Date.now() - startedAt < limitMs) {
      if (s.captured > 0) {
        logInfo('旁听：等待期间播放器已自行取片（已抄到分片），转入正常扫掠');
        return;
      }
      await CdpPassiveSniffer.ensureContexts(s);
      if (!CdpPassiveSniffer.alive(s)) {
        return;
      }
      const list: PlayerCandidate[] = await CdpPassiveSniffer.probeCandidates(s);
      if (!CdpPassiveSniffer.alive(s)) {
        return;
      }
      let ready: PlayerCandidate | null = CdpPassiveSniffer.firstReadyCandidate(s);
      const best: PlayerCandidate | null = list.length > 0 ? list[0] : null;
      // 对最优候选做唤醒并回读状态（等待判读行与就绪复核共用这次回读）
      let vis: string = '?';
      let netState: number = -1;
      let wakeRs: number = -1;
      if (ready === null && best !== null) {
        let r: string = '';
        try {
          r = await CdpPassiveSniffer.evaluateIn(best.ctxId,
            CdpPassiveSniffer.wakeExpr(best.videoIndex));
        } catch (e) {
          r = '';
        }
        if (!CdpPassiveSniffer.alive(s)) {
          return;
        }
        if (r.length > 0) {
          const visM: RegExpExecArray | null = /vis=([^:]+)/.exec(r);
          if (visM) {
            vis = visM[1];
          }
          const nsM: RegExpExecArray | null = /:ns=(\d+)/.exec(r);
          if (nsM) {
            netState = parseInt(nsM[1]);
          }
          const rsM: RegExpExecArray | null = /:rs=(\d+)/.exec(r);
          if (rsM) {
            wakeRs = parseInt(rsM[1]);
          }
          const durM: RegExpExecArray | null = /:dur=([0-9.]+)/.exec(r);
          if (durM) {
            const wakeDur: number = parseFloat(durM[1]);
            if (wakeDur > best.duration) {
              // 探测快照之后元数据刚到：以唤醒回读为准复核就绪
              best.duration = wakeDur;
              if (CdpPassiveSniffer.candidateReady(s, best)) {
                ready = best;
              }
            }
          }
        }
      }
      // r600：跨域 iframe 候选尽早唤醒——除最优外再唤醒次优至多 2 个，
      // 不长期被动观察 dur=0（真播放器可能排在广告候选之后）
      if (ready === null && list.length > 1) {
        for (let wi: number = 1; wi < Math.min(3, list.length); wi++) {
          try {
            await CdpPassiveSniffer.evaluateIn(list[wi].ctxId,
              CdpPassiveSniffer.wakeExpr(list[wi].videoIndex));
          } catch (e) {
            // 唤醒失败静默，下一轮复评再试
          }
          if (!CdpPassiveSniffer.alive(s)) {
            return;
          }
        }
      }
      if (ready !== null) {
        const elapsed: number = Math.round((Date.now() - startedAt) / 1000);
        const hostReq: boolean = ready.frameId.length > 0 &&
          s.playlistHostFrames.has(ready.frameId);
        logInfo(`旁听：播放器已就绪（origin=${ready.origin} dur=${ready.duration} 分片流量=${ready.hasTraffic ? '有' : '无'} 清单主机请求=${hostReq ? '有' : '无'}，等待 ${elapsed} 秒），转入正常扫掠`);
        CdpPassiveSniffer.applySelection(s, ready, '等待就绪');
        const st: string = await CdpPassiveSniffer.controlVideo(s, -1);
        if (CdpPassiveSniffer.alive(s)) {
          logInfo(`旁听：已起播（静音 8 倍速）：${st}`);
        }
        return;
      }
      // 等待判读行：据此区分三种情形——「脚本没跑」（尚无候选或清单
      // 主机请求恒无）、「清单拉了但没挂源」（清单主机请求=有而 dur
      // 恒 0）、「已就绪但发现没认」（dur 在候选行/回读里已变正，下
      // 一轮即转扫掠）
      const elapsedSec: number = Math.round((Date.now() - startedAt) / 1000);
      if (best !== null) {
        const hostReq: boolean = best.frameId.length > 0 &&
          s.playlistHostFrames.has(best.frameId);
        const rsShow: number = wakeRs >= 0 ? wakeRs : best.readyState;
        logInfo(`旁听：等待播放器就绪（已等 ${elapsedSec}/${limitSec} 秒，最优候选 origin=${best.origin} dur=${best.duration} rs=${rsShow} ns=${netState >= 0 ? netState : '?'} 清单主机请求=${hostReq ? '有' : '无'} 可见性=${vis}）`);
      } else {
        logInfo(`旁听：等待播放器就绪（已等 ${elapsedSec}/${limitSec} 秒，尚无含 video 的候选，清单主机请求=${s.playlistHostFrames.size > 0 ? '有' : '无'}）`);
      }
      // 等待过半仍无任何清单主机请求：播放器脚本多半没跑起来，重载
      // 宿主页一次再继续等（清理全部前置到重载之前，同解死结口径）
      if (!reloadUsed && Date.now() >= halfAt && s.playlistHostFrames.size === 0) {
        reloadUsed = true;
        logWarn('旁听：等待期仍无任何清单主机请求，重载宿主页一次唤醒播放器（等待期重载）');
        CdpPassiveSniffer.bumpNavGen(s);
        s.contexts.clear();
        s.playerCtxId = -1;
        s.controlReady = false;
        s.triedWrong.clear();
        s.candidatesExhausted = false;
        s.candidates = [];
        const ok: boolean = await SniffHost.reloadPage(s.pageReferer);
        if (!CdpPassiveSniffer.alive(s)) {
          return;
        }
        if (!ok) {
          logWarn('旁听：等待期重载宿主页失败，继续等待');
        } else {
          await CdpPassiveSniffer.sleepMs(1500);
          if (!CdpPassiveSniffer.alive(s)) {
            return;
          }
        }
        continue;
      }
      await CdpPassiveSniffer.sleepMs(CdpPassiveSniffer.reevalIntervalMs(s));
    }
    if (CdpPassiveSniffer.alive(s)) {
      logWarn(`旁听：等待播放器就绪超时（${limitSec} 秒内无候选就绪），按既有口径继续扫掠`);
    }
  }

  /** 探各 frame 上下文里有没有 video 元素，定位播放器所在上下文。 */
  private static async discoverPlayer(s: SniffSession): Promise<void> {
    if (!s.runtimeOk) {
      logWarn('旁听：Runtime 域不可用，无法控制播放器，仅被动监听');
      return;
    }
    await CdpPassiveSniffer.ensureContexts(s);
    if (!CdpPassiveSniffer.alive(s)) {
      return;
    }
    // r528：全候选枚举 + 打分后选最高分（旧版探到第一个含 video 就收，
    // 多 video 页面会抓中广告组件——见文件头 r528 段）
    const list: PlayerCandidate[] = await CdpPassiveSniffer.probeCandidates(s);
    if (!CdpPassiveSniffer.alive(s)) {
      return;
    }
    if (list.length === 0) {
      logWarn(`旁听：未找到含 video 的播放器上下文（探测 ${s.lastProbeCtxCount} 个），仅被动监听`);
      return;
    }
    CdpPassiveSniffer.applySelection(s, list[0], '定位');
  }

  /**
   * r528 持续复评：首片抄到之前按周期重枚举候选。真播放器可能晚就绪
   * （半载入页面）——新枚举里出现严格更优者（某帧已有匹配流量、或
   * duration 已出现）就中途切换；当前无控制权时有候选即补位选中。
   * 切换走 applySelection（宽限重新起算），随后立即起播新目标。
   */
  private static async reEvaluate(s: SniffSession): Promise<void> {
    s.lastReevalAt = Date.now();
    if (!s.runtimeOk) {
      return;
    }
    await CdpPassiveSniffer.ensureContexts(s);
    if (!CdpPassiveSniffer.alive(s)) {
      return;
    }
    const list: PlayerCandidate[] = await CdpPassiveSniffer.probeCandidates(s);
    if (!CdpPassiveSniffer.alive(s) || list.length === 0) {
      return;
    }
    const best: PlayerCandidate = list[0];
    if (!s.controlReady || s.playerCtxId < 0) {
      CdpPassiveSniffer.applySelection(s, best, '复评补位');
      const st0: string = await CdpPassiveSniffer.controlVideo(s, -1);
      if (CdpPassiveSniffer.alive(s)) {
        logInfo(`旁听：已起播（静音 8 倍速）：${st0}`);
      }
      return;
    }
    if (best.ctxId === s.playerCtxId) {
      return;
    }
    const cur: PlayerCandidate | null = CdpPassiveSniffer.selectedCandidate(s);
    const curScore: number = cur ? cur.score : -1;
    if (best.score > curScore) {
      logInfo(`旁听：复评发现更优候选（origin=${best.origin}，dur=${best.duration}，流量=${best.hasTraffic ? '有' : '无'}，得分 ${best.score} > 当前 ${curScore}），切换播放器`);
      CdpPassiveSniffer.applySelection(s, best, '复评切换');
      const st1: string = await CdpPassiveSniffer.controlVideo(s, -1);
      if (CdpPassiveSniffer.alive(s)) {
        logInfo(`旁听：已起播（静音 8 倍速）：${st1}`);
      }
    }
  }

  /**
   * r528 抓错判定与切换：当前候选起播已过宽限期、duration 复探仍为 0、
   * 且宽限内没有任何匹配分片响应——它不是真播放器（广告组件一类）。
   * 判抓错不消耗三振：标记降权后换下一个未试候选并起播；候选轮完回
   * false，调用方按既有三振口径计数。返回 true = 已切换（本轮不计数）。
   * 注：宽限内若有匹配响应到过（哪怕来自别的 frame），不在此判抓错——
   * 那是「真播放器在别处」，由持续复评按流量信号切换。
   */
  private static async trySwitchWrongTarget(s: SniffSession): Promise<boolean> {
    if (s.candidatesExhausted || s.captured > 0) {
      return false;
    }
    if (!s.controlReady || s.playerCtxId < 0 || s.candidateSelectedAt <= 0) {
      return false;
    }
    if (Date.now() - s.candidateSelectedAt < CdpPassiveSniffer.wrongTargetGraceMs(s)) {
      return false;
    }
    if (s.matchedResponses !== s.candidateTrafficAtSelect) {
      return false;
    }
    // 复探当前候选：元数据可能刚到（duration 变正）或其 frame 已开始发片
    const ctx: CtxInfo | undefined = s.contexts.get(s.playerCtxId);
    if (ctx) {
      let r: string = '';
      try {
        r = await CdpPassiveSniffer.evaluateIn(ctx.id, CdpPassiveSniffer.probeExpr());
      } catch (e) {
        r = '';
      }
      if (!CdpPassiveSniffer.alive(s)) {
        return false;
      }
      if (r.length > 0) {
        const hasTraffic: boolean = ctx.frameId.length > 0 && s.trafficFrames.has(ctx.frameId);
        const fresh: PlayerCandidate | null =
          CdpPassiveSniffer.parseProbeResult(ctx, r, hasTraffic);
        if (fresh !== null && (fresh.duration > 0 || fresh.hasTraffic)) {
          // 已变真：刷新候选表里的快照，本轮不切换
          fresh.score = CdpPassiveSniffer.scoreCandidate(s, fresh);
          for (let i: number = 0; i < s.candidates.length; i++) {
            if (s.candidates[i].ctxId === fresh.ctxId) {
              s.candidates[i] = fresh;
              break;
            }
          }
          return false;
        }
      }
    }
    const badOrigin: string = s.playerOrigin;
    s.triedWrong.add(s.playerCtxId);
    logWarn(`旁听：抓错目标（origin=${badOrigin}，起播满 ${Math.round(CdpPassiveSniffer.wrongTargetGraceMs(s) / 1000)} 秒 duration 仍为 0 且无匹配分片响应），换下一个候选（不计无收获）`);
    let next: PlayerCandidate | null = null;
    for (const c of s.candidates) {
      if (c.ctxId !== s.playerCtxId && !s.triedWrong.has(c.ctxId)) {
        next = c;
        break;
      }
    }
    if (next === null) {
      s.candidatesExhausted = true;
      logWarn('旁听：候选已轮完仍无匹配分片流量，回到跳播无收获计数');
      return false;
    }
    CdpPassiveSniffer.applySelection(s, next, '抓错换候选');
    const st: string = await CdpPassiveSniffer.controlVideo(s, -1);
    if (CdpPassiveSniffer.alive(s)) {
      logInfo(`旁听：已起播（静音 8 倍速）：${st}`);
    }
    return true;
  }

  /** 控制播放器：静音、8 倍速、（可选）跳到 t 秒、确保在播。返回状态串。 */
  private static async controlVideo(s: SniffSession, seekTo: number): Promise<string> {
    if (s.playerCtxId < 0) {
      return '无控制权';
    }
    const seek: string = seekTo >= 0 ? `try{v.currentTime=${seekTo.toFixed(2)};}catch(e){}` : '';
    // r528：控制对象是选中候选在其帧内的那个 video（发现阶段定的序号）
    const js: string = '(function(){try{var vs=document.querySelectorAll(\'video\');' +
      `var v=vs[${s.playerVideoIndex}]||vs[0];` +
      'if(!v){return \'novid\';}v.muted=true;try{v.playbackRate=8;}catch(e){}' + seek +
      'var p=v.play();if(p&&p.catch){p.catch(function(e){});}' +
      'return \'t=\'+Math.round(v.currentTime*10)/10+\' dur=\'+Math.round(v.duration||0)+\' \'+(v.paused?\'paused\':\'playing\');' +
      '}catch(e){return \'err:\'+e.message;}})()';
    try {
      return await CdpPassiveSniffer.evaluateIn(s.playerCtxId, js);
    } catch (e) {
      return `evaluate失败:${(e as Error).message}`;
    }
  }

  /**
   * 定位播放器并起播（扫掠开局与解死结重载后共用）。宿主页是现载入的，
   * 播放器 iframe 的执行上下文可能晚到：首次没定位到时多探几轮（每 3 秒、
   * 至多 3 次），别过早降为纯被动监听。开局口径（r518）：仅在一片未抄时
   * 重探；重载后（afterReload=true）上下文必是全新的，没定位到就重探，
   * 与已抄数无关。
   */
  private static async preparePlayer(s: SniffSession, afterReload: boolean): Promise<void> {
    if (afterReload) {
      // r528：重载后上下文全是新的（id 变了），候选轮换状态一并重置——
      // 旧页面的抓错标记/轮完标记对新页面无意义
      s.triedWrong.clear();
      s.candidatesExhausted = false;
      s.candidates = [];
    }
    await CdpPassiveSniffer.discoverPlayer(s);
    for (let retry: number = 0; retry < CdpPassiveSniffer.PREPARE_RETRY_MAX && CdpPassiveSniffer.alive(s) &&
      !s.controlReady && s.runtimeOk && (afterReload || s.captured === 0); retry++) {
      await CdpPassiveSniffer.sleepMs(CdpPassiveSniffer.PREPARE_RETRY_MS);
      if (!CdpPassiveSniffer.alive(s)) {
        return;
      }
      logInfo(`旁听：播放器上下文未到，重探（第 ${retry + 1} 次）`);
      await CdpPassiveSniffer.discoverPlayer(s);
    }
    if (!CdpPassiveSniffer.alive(s)) {
      return;
    }
    if (s.controlReady) {
      if (afterReload) {
        // r525：重载后控制权恢复的判读行（与首次定位的日志区分开）
        logInfo(`旁听：播放器已重新定位（origin=${s.playerOrigin}），恢复扫掠控制`);
      }
      const state: string = await CdpPassiveSniffer.controlVideo(s, -1);
      logInfo(`旁听：已起播（静音 8 倍速）：${state}`);
    }
  }

  /** 目标片的时间区间是否已完全落在播放器 buffered 内（在内 = 不会再发请求）。 */
  private static async bufferedCovers(s: SniffSession, target: number): Promise<boolean> {
    if (!s.controlReady || s.playerCtxId < 0) {
      return false;
    }
    const start: number = s.cumStart[target];
    const dur: number = s.durations[target] > 0 ? s.durations[target] : 5;
    const end: number = start + dur;
    const expr: string = '(function(){try{var vs=document.querySelectorAll(\'video\');' +
      `var v=vs[${s.playerVideoIndex}]||vs[0];` +
      'if(!v){return \'novid\';}var b=v.buffered;' +
      `for(var i=0;i<b.length;i++){if(b.start(i)<=${(start + 0.5).toFixed(2)}&&b.end(i)>=${(end - 0.5).toFixed(2)}){return 'covered';}}` +
      'return \'no\';}catch(e){return \'err:\'+e.message;}})()';
    try {
      const r: string = await CdpPassiveSniffer.evaluateIn(s.playerCtxId, expr);
      return r === 'covered';
    } catch (e) {
      return false;
    }
  }

  /**
   * r521 解死结：一轮无收获且目标片已在播放器缓冲内时——它不会再发任何
   * 请求，扫掠再怎么 seek 都等不到响应（r519 就是死等第 0 片熔断的）。
   * 对策：重载宿主页（CDP 已挂载、Network 仍 enable），播放器从头加载、
   * 目标片必然重新请求；重载后重新定位起播。返回 true = 已解死结（本轮
   * 无收获不计数）；false = 不适用（未缓冲/无控制权/已达会话级上限/重载
   * 失败），调用方按原口径计数。
   * r525 顺序修正：旧页面的在途登记与上下文清理必须在重载**之前**做完——
   * reloadPage 等 onPageEnd 才返回，新页面的 executionContextCreated 在
   * 等待期间就已登记进表，重载后才清表会把新上下文一并抹掉、且不会再有
   * 补发事件，控制权从此恒「探测 0 个」（r524 真机实证）。
   */
  private static async tryReloadBreak(s: SniffSession, target: number): Promise<boolean> {
    if (s.reloadBreaks >= CdpPassiveSniffer.RELOAD_BREAK_MAX) {
      return false;
    }
    if (!await CdpPassiveSniffer.bufferedCovers(s, target)) {
      return false;
    }
    if (!CdpPassiveSniffer.alive(s)) {
      return false;
    }
    const n: number = s.reloadBreaks + 1;
    logWarn(`旁听：第 ${target} 片已在播放器缓冲内、不会再有请求可抄，重载宿主页逼出请求（解死结第 ${n} 次，不计无收获）`);
    // r525：清理全部前置到重载之前（见函数头定性）——旧页面的在途请求
    // 登记与执行上下文此刻作废；重载等待期间新页面的上下文登记进空表、
    // 不会被误清。抄取计时重新起算，别让心跳/无控制权收尾口径按重载前
    // 的空窗误判。若重载失败、旧页上下文已被清，discoverPlayer 的
    // Runtime 重播兜底会把在存上下文重新登记回来，不至恒 0。
    CdpPassiveSniffer.bumpNavGen(s);
    s.contexts.clear();
    s.playerCtxId = -1;
    s.controlReady = false;
    s.lastCaptureAt = Date.now();
    const ok: boolean = await SniffHost.reloadPage(s.pageReferer);
    if (!CdpPassiveSniffer.alive(s)) {
      // 会话已在重载期间收尾：别再回失败计数路径（调用方会再判 alive）
      return true;
    }
    if (!ok) {
      logWarn('旁听：解死结重载失败，本轮仍按无收获计数');
      return false;
    }
    s.reloadBreaks = n;
    await CdpPassiveSniffer.sleepMs(1500);
    if (!CdpPassiveSniffer.alive(s)) {
      return true;
    }
    await CdpPassiveSniffer.preparePlayer(s, true);
    return true;
  }

  /** 扫掠主循环：起播 → 逐段跳播逼取 → 覆盖满或预算耗尽收尾。 */
  private static async runSweep(s: SniffSession): Promise<void> {
    // 先给播放器自然缓冲留几秒（页面刚打开时它自己就会先拉一批）
    await CdpPassiveSniffer.sleepMs(2500);
    if (!CdpPassiveSniffer.alive(s)) {
      return;
    }
    await CdpPassiveSniffer.preparePlayer(s, false);
    if (!CdpPassiveSniffer.alive(s)) {
      return;
    }
    s.lastReevalAt = Date.now();
    // r531 等待就绪：发现时全部候选未就绪（dur 均为 0、无分片流量、
    // 无清单主机请求）就不许锁死候选开扫——先进入等待状态（不计三振、
    // 不判抓错），任一候选就绪再转入下面的正常扫掠；jd60 那种播放器
    // 立即就绪的场景 firstReadyCandidate 当场命中、零等待直接跳过
    if (s.captured === 0 && s.runtimeOk &&
      CdpPassiveSniffer.firstReadyCandidate(s) === null) {
      await CdpPassiveSniffer.waitForPlayerReady(s);
      if (!CdpPassiveSniffer.alive(s)) {
        return;
      }
      s.lastReevalAt = Date.now();
    }
    const deadline: number = s.startedAt + CdpPassiveSniffer.SESSION_MAX_MS;
    let failedSeeks: number = 0;
    while (CdpPassiveSniffer.alive(s) && s.covered.size < s.total && Date.now() < deadline) {
      // r528 持续复评：首片之前按周期重枚举候选，真播放器晚就绪/更优
      // 候选出现时中途切换（半载入时周期放宽，见 reevalIntervalMs）
      if (s.captured === 0 &&
        Date.now() - s.lastReevalAt >= CdpPassiveSniffer.reevalIntervalMs(s)) {
        await CdpPassiveSniffer.reEvaluate(s);
        if (!CdpPassiveSniffer.alive(s)) {
          return;
        }
      }
      let target: number = -1;
      for (let i: number = 0; i < s.total; i++) {
        if (!s.covered.has(i)) {
          target = i;
          break;
        }
      }
      if (target < 0) {
        break;
      }
      // r547：记下扫掠当前目标——落选 200 响应的候选地址按它归属
      s.sweepTarget = target;
      if (!s.controlReady) {
        // 没控制权：只能等播放器自己播；长时间没新分片就如实收尾
        // r528：半载入时收尾窗口放宽 3 倍（真播放器可能只是晚熟）
        const idleLimit: number = s.halfLoaded ?
          CdpPassiveSniffer.IDLE_GIVEUP_MS * 3 : CdpPassiveSniffer.IDLE_GIVEUP_MS;
        if (Date.now() - s.lastCaptureAt > idleLimit) {
          CdpPassiveSniffer.endSession(s,
            `无播放器控制权且 ${Math.round(idleLimit / 1000)} 秒无新分片`, true);
          return;
        }
        await CdpPassiveSniffer.sleepMs(3000);
        continue;
      }
      const dur: number = s.durations[target] > 0 ? s.durations[target] : 5;
      const t: number = s.cumStart[target] + Math.min(0.5, dur / 2);
      const beforeCaptured: number = s.captured;
      const state: string = await CdpPassiveSniffer.controlVideo(s, t);
      if (!CdpPassiveSniffer.alive(s)) {
        return;
      }
      logInfo(`旁听：跳播扫掠 → 第 ${target} 片（t=${t.toFixed(1)}s，播放器 ${state}），覆盖 ${s.covered.size}/${s.total}`);
      const seekAtMs: number = Date.now();
      let stallDumped: boolean = false;
      // r528：首片之前且选中候选 duration 仍为 0（疑似假目标）时，本轮
      // 等待封顶在抓错宽限——宽限一到就去判抓错换候选，不空等满 20 秒
      let waitMs: number = CdpPassiveSniffer.SEEK_WAIT_MS;
      const selCand: PlayerCandidate | null = CdpPassiveSniffer.selectedCandidate(s);
      if (s.captured === 0 && selCand !== null && selCand.duration <= 0) {
        waitMs = Math.min(waitMs, CdpPassiveSniffer.wrongTargetGraceMs(s));
      }
      const waitEnd: number = Date.now() + waitMs;
      while (CdpPassiveSniffer.alive(s) && Date.now() < waitEnd && !s.covered.has(target)) {
        // 播放器顺带缓冲了后面几片也算有收获，不必死等目标片
        if (s.captured - beforeCaptured >= 4) {
          break;
        }
        // r520 诊断：seek 后 10 秒仍无新抄取 → 补一行现场（buffered + 最近
        // 5 条响应样本）；不 await、不改扫掠节奏，一次 seek 只记一行
        if (!stallDumped && s.captured === beforeCaptured &&
          Date.now() - seekAtMs >= 10000) {
          stallDumped = true;
          CdpPassiveSniffer.diagDumpStall(s, target).catch((e: Error) => {
            // 诊断失败不影响扫掠
          });
        }
        await CdpPassiveSniffer.sleepMs(500);
      }
      if (!CdpPassiveSniffer.alive(s)) {
        return;
      }
      if (!s.covered.has(target) && s.captured === beforeCaptured) {
        // r528 抓错换候选：先分清这轮无收获是不是「控制的是假播放器」
        // ——是则换候选、本轮不计无收获（计入三振只会重演 r527 的误杀：
        // 对着广告 video seek 满三轮、真播放器始终没被控制过）
        const switched: boolean = await CdpPassiveSniffer.trySwitchWrongTarget(s);
        if (!CdpPassiveSniffer.alive(s)) {
          return;
        }
        if (switched) {
          continue;
        }
        // r521 解死结：先分清这轮无收获是不是「目标片已在缓冲里、根本不会
        // 再有请求」——是则重载宿主页逼出请求、本轮不计无收获（熔断惩罚的
        // 应是机制真失效：播放器异常/CDN 拒请求等；已缓冲是已知成因 + 有
        // 确定解法，计数只会误杀本可救活的会话，r519 即如此死在第 0 片）。
        // 解死结有会话级上限（RELOAD_BREAK_MAX），超限后回到原计数，页面
        // 真坏掉时仍会熔断收场，不会无限重载空转。
        const broke: boolean = await CdpPassiveSniffer.tryReloadBreak(s, target);
        if (!CdpPassiveSniffer.alive(s)) {
          return;
        }
        if (broke) {
          continue;
        }
        failedSeeks++;
        if (failedSeeks >= 3) {
          CdpPassiveSniffer.endSession(s, `连续 3 次跳播无收获（卡在第 ${target} 片）`, true);
          return;
        }
      } else {
        failedSeeks = 0;
      }
    }
    if (!CdpPassiveSniffer.alive(s)) {
      return;
    }
    if (s.covered.size >= s.total) {
      CdpPassiveSniffer.endSession(s, '全部覆盖', false);
    } else {
      CdpPassiveSniffer.endSession(s,
        `扫掠预算耗尽（${Math.round(CdpPassiveSniffer.SESSION_MAX_MS / 60000)} 分钟）`, true);
    }
  }

  // ---------------- 字段提取（与 CdpFetcher 同口径：ArkTS 禁 JSON.parse 提 any） ----------------

  private static decodeBody(body: string, base64Encoded: boolean): ArrayBuffer {
    if (base64Encoded) {
      if (body.length === 0) {
        return new ArrayBuffer(0);
      }
      const u8: Uint8Array = new util.Base64Helper().decodeSync(body);
      return u8.buffer.slice(u8.byteOffset, u8.byteOffset + u8.byteLength);
    }
    const text: string = CdpPassiveSniffer.unescapeJsonString(body);
    if (text.length === 0) {
      return new ArrayBuffer(0);
    }
    // r569：文本支是 cp1252 解码串，逆映射回原始字节（勿 UTF-8 编码）
    return encodeCp1252Block(text);
  }

  private static unescapeJsonString(s: string): string {
    let out: string = '';
    let i: number = 0;
    while (i < s.length) {
      const ch: string = s.charAt(i);
      if (ch === '\\' && i + 1 < s.length) {
        const next: string = s.charAt(i + 1);
        if (next === 'n') {
          out += '\n';
          i += 2;
        } else if (next === 'r') {
          out += '\r';
          i += 2;
        } else if (next === 't') {
          out += '\t';
          i += 2;
        } else if (next === '"') {
          out += '"';
          i += 2;
        } else if (next === '\\') {
          out += '\\';
          i += 2;
        } else if (next === '/') {
          out += '/';
          i += 2;
        } else if (next === 'b') {
          out += '\b';
          i += 2;
        } else if (next === 'f') {
          out += '\f';
          i += 2;
        } else if (next === 'u' && i + 5 < s.length) {
          const code: number = parseInt(s.substring(i + 2, i + 6), 16);
          if (!isNaN(code)) {
            out += String.fromCharCode(code);
            i += 6;
          } else {
            out += next;
            i += 2;
          }
        } else {
          out += next;
          i += 2;
        }
      } else {
        out += ch;
        i += 1;
      }
    }
    return out;
  }

  private static extractString(json: string, key: string): string {
    const pattern: string = '"' + key + '":\\s*"((?:[^"\\\\]|\\\\.)*)"';
    const re: RegExp = new RegExp(pattern);
    const m: RegExpExecArray | null = re.exec(json);
    return m ? m[1] : '';
  }

  private static extractNumber(json: string, key: string): number {
    const pattern: string = '"' + key + '":\\s*(-?\\d+)';
    const re: RegExp = new RegExp(pattern);
    const m: RegExpExecArray | null = re.exec(json);
    return m ? parseInt(m[1], 10) : -1;
  }

  private static extractBool(json: string, key: string): boolean {
    return json.indexOf('"' + key + '":true') >= 0;
  }
}
