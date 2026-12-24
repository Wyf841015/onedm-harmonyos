/**
 * Aria2 NAPI 桥接的 ArkTS 侧入口（r247）。
 * 静态 import 'libentry.so'：如果 .so 缺失/加载失败，import 抛错；
 * 调用方（HlsDownloader/DownloadEngine）用动态 import 加载本模块，
 * 捕获失败后退回原有下载路径，应用不会因此起不来。
 *
 * r253：NAPI 侧的配置不再写死，调用方只传 url/outPath/请求头/可选 Range，
 * 会话选项每次下载都按 SettingsStore 里的 Aria2 设置现拼（aria2OptionsString）
 * 当第 5 个参数传给 native；默认值 = 用户实测能下通的那套（奇妙下载截图，2026-11-24）：
 * User-Agent Transmission/2.94，16 线程，最小分片 20MB，单服务器 16 连接，
 * 超时 60s，重试 5 次，预分配 none，磁盘缓存 16MB，断点续传开。
 */
import fs from '@ohos.file.fs';
import util from '@ohos.util';
import aria2 from 'libentry.so';
import { SettingsStore } from './SettingsStore';
import { logInfo, logWarn } from '../utils/Logger';

/** 把请求头 Record 转成 "Key: Value\r\n..." 串（native 侧按行拆）。 */
function headersToString(headers: Record<string, string>): string {
  let s: string = '';
  for (const k of Object.keys(headers)) {
    const v: string = headers[k] ?? '';
    if (v.length > 0) {
      s += `${k}: ${v}\r\n`;
    }
  }
  return s;
}

/** Aria2 下载进度回调：completed 已下载字节，total 总字节（未知为 0）。 */
export type Aria2ProgressCallback = (completed: number, total: number) => void;

/** r473：会话等待回调：true = 本调用在等会话（已有 aria2 调用在途、native
 * 互斥还没轮到它），false = 本调用首次进度到达（已拿到会话、开始出数据）。 */
export type Aria2SessionWaitCallback = (waiting: boolean) => void;

/** r473：aria2 调用在途计数（download 系经 downloadOrThrow、downloadBatch
 * 各自进出，本模块是全应用唯一的 aria2 调用路径）：native 单会话互斥
 * （g_aria2Mutex），计数 >0 时新调用必然在等锁，据此判等待——近似口径，
 * 与 native 的 FIFO 顺序一致即可，不追求精确到拿锁瞬间。 */
let aria2CallsInFlight: number = 0;

/** r473：一次 aria2 调用的占用记账（见 aria2CallsInFlight）。 */
interface Aria2SessionTrack {
  /** 本调用首次进度到达时调（只第一次有效）：曾报等待的在此翻回不等待 */
  firstProgress: () => void;
  /** 调用结束时调（resolve/reject 都要走）：释放占用计数 */
  leave: () => void;
}

function aria2SessionEnter(onSessionWait?: Aria2SessionWaitCallback): Aria2SessionTrack {
  const waiting: boolean = aria2CallsInFlight > 0;
  aria2CallsInFlight++;
  let flipped: boolean = false;
  if (waiting && onSessionWait) {
    onSessionWait(true);
  }
  return {
    firstProgress: (): void => {
      if (waiting && !flipped) {
        flipped = true;
        if (onSessionWait) {
          onSessionWait(false);
        }
      }
    },
    leave: (): void => {
      aria2CallsInFlight--;
    }
  };
}

/** r515：TLS 指纹整形的 native 结论只打一次（在首次 Aria2 调用结束后取，
 *  那时 native 已在 libraryInit 前写好结论串）。旧 .so 无此导出时静默跳过、
 *  下次调用再试（typeof 检查很便宜）。 */
let tlsShapingInfoLogged: boolean = false;

function logTlsShapingInfoOnce(): void {
  if (tlsShapingInfoLogged) {
    return;
  }
  try {
    const fn = (aria2 as Record<string, Object>)['getTlsShapingInfo'];
    if (typeof fn !== 'function') {
      return;
    }
    const info: string = (fn as () => string)();
    if (info.length > 0) {
      tlsShapingInfoLogged = true;
      logInfo(info);
    }
  } catch (e) {
    // 忽略：诊断信息拿不到不影响下载
  }
}

/** Aria2 下载单个文件到 outPath（outPath 父目录须已存在）。成功 resolve，失败 reject。
 *  r253：可选 onProgress，下载进行中约每 200ms 报一次进度。
 *  r456：可选 cancelKey——本轮下载的取消键，cancelDownload(同键) 可中断它；
 *  被取消时 reject 的 Error message 含 ARIA2_CANCELLED 标记（见 isAria2Cancelled）。
 *  r491：可选 perTaskLimitKBps——单任务限速（KB/s，>0 才生效），覆盖会话选项里
 *  的 max-download-limit 一行（aria2 的 K 后缀即 KiB/s，与设置页 KB/s 同口径）；
 *  不传/0 时选项串逐字不变。全局 max-overall-download-limit 不受影响、仍同时生效。 */
export async function download(url: string, outPath: string,
  headers: Record<string, string>, range?: string,
  onProgress?: Aria2ProgressCallback, cancelKey?: string,
  onSessionWait?: Aria2SessionWaitCallback, perTaskLimitKBps?: number,
  parallelSmallStream?: boolean, fastTimeout?: boolean,
  resumePartial?: boolean, singleConnection?: boolean,
  connectionLimit?: number, retryWaitSec?: number): Promise<void> {
  await downloadOrThrow(url, outPath, headers, range, onProgress, cancelKey, onSessionWait,
    perTaskLimitKBps, parallelSmallStream, fastTimeout, resumePartial, singleConnection,
    connectionLimit, retryWaitSec);
}

/** r639：直链断点续传选项。native 会话默认 allow-overwrite=true：暂停时
 * removeDownload(force) 强摘后 .aria2 控制文件常缺失，恢复时 aria2 见
 * 已有文件无控制文件即按 allow-overwrite 从头覆写（88MB→0 重下真因）。
 * resumePartial 时强制 continue=true + allow-overwrite=false（无控制文件
 * 也按已有字节 Range 续），并 auto-save-interval=5 周期落控制文件，
 * 暂停强摘前大概率已有 direct.tmp.aria2。仅直链传 true，HLS 分片不传。 */
/** 非视频直链单连接：签名文件 CDN 对多连接 Range 不友好（真机 .hap
 * 29.7MB 两次都在约 11.6MB 被截断且 aria2 误判完成），split=1 单连接
 * 顺序下，半成品是连续前缀、截断后可原生 Range 追加补齐。 */
function optionsWithSingleConnection(base: string): string {
  return base.split('\n').map((line: string): string => {
    if (line.startsWith('split=')) { return 'split=1'; }
    if (line.startsWith('max-connection-per-server=')) {
      return 'max-connection-per-server=1';
    }
    return line;
  }).join('\n');
}

/** r887：慢速自适应连接上限——split 与 max-connection-per-server
 * 同时压到 limit（只压一处另一处仍会开满连接），retry-wait 抬到
 * 退避值；只收紧不放宽用户设置（limit 大于设置时保持设置）。 */
function optionsWithConnectionLimit(base: string, limit: number,
  retryWaitSec: number): string {
  return base.split('\n').map((line: string): string => {
    if (line.startsWith('split=')) {
      const cur: number = parseInt(line.substring(6), 10);
      return `split=${isNaN(cur) ? limit : Math.min(cur, limit)}`;
    }
    if (line.startsWith('max-connection-per-server=')) {
      const cur: number = parseInt(line.substring(26), 10);
      return `max-connection-per-server=${isNaN(cur) ? limit : Math.min(cur, limit)}`;
    }
    if (line.startsWith('retry-wait=') && retryWaitSec > 0) {
      const cur: number = parseInt(line.substring(11), 10);
      return `retry-wait=${isNaN(cur) ? retryWaitSec : Math.max(cur, retryWaitSec)}`;
    }
    return line;
  }).join('\n');
}

function optionsWithResumePartial(base: string): string {
  const lines: string[] = base.split('\n').filter((l: string): boolean =>
    !l.startsWith('continue=') && !l.startsWith('allow-overwrite=') &&
    !l.startsWith('auto-save-interval='));
  lines.push('continue=true');
  lines.push('allow-overwrite=false');
  lines.push('auto-save-interval=5');
  return lines.join('\n');
}

/** r603：主动把某次下载留下的 aria2.log 尾部记进运行日志（超时/取消等
 *  native 未走失败收尾的路径也能拿到底层原因）。读不到不阻塞。 */
export function dumpLogTail(outPath: string): void {
  dumpAria2LogTail(outPath);
}

/** r491：把会话选项串里的 max-download-limit 行换成单任务限速值（KB/s → aria2 的 NK） */
/** r635：HLS 清单/分片快速熔断选项——connect-timeout=5、timeout=8，
 * 且 max-tries 收为 1：只压超时不收重试次数的话，握手卡死仍要连试
 * 设置的 5 次（5s×5+retry-wait），熔断回落照样迟到。HLS 侧失败有
 * 原生/会话头/uTLS 兜底链承接，Aria2 本级只试一轮。直链下载不传
 * 此标志、仍吃设置页全局超时/重试。 */
function optionsWithFastTimeout(base: string): string {
  return base.split('\n').map((line: string): string => {
    if (line.startsWith('connect-timeout=')) {
      return 'connect-timeout=5';
    }
    if (line.startsWith('timeout=')) {
      return 'timeout=8';
    }
    if (line.startsWith('max-tries=')) {
      return 'max-tries=1';
    }
    return line;
  }).join('\n');
}

function optionsWithPerTaskLimit(base: string, perTaskLimitKBps: number): string {
  const lines: string[] = base.split('\n')
    .filter((l: string): boolean => !l.startsWith('max-download-limit='));
  lines.push(`max-download-limit=${perTaskLimitKBps}K`);
  return lines.join('\n');
}

/** r463：批量下载的一项（与 HLS 一批分片一一对应，下标即批内序号）。 */
export interface Aria2BatchItem {
  url: string;
  outPath: string;
  headers: Record<string, string>;
  /** "" 表示整文件，否则 "start-end"（BYTERANGE 分片用） */
  range: string;
}

/** r463：批量下载的一项结果（与 items 按下标严格对齐）。 */
export interface Aria2BatchItemResult {
  ok: boolean;
  /** 该项失败/取消的原因串（成功时为空）；cancelled 为 true 时含 ARIA2_CANCELLED 标记 */
  error: string;
  cancelled: boolean;
}

/** r463：批量进度回调：index 是项下标，completed/total 同单文件口径。 */
export type Aria2BatchProgressCallback = (index: number, completed: number, total: number) => void;

/** native 逐项结果 JSON 的形状（与 napi_init.cpp 的 SerializeBatchResults 对应）。 */
interface Aria2BatchResultJson {
  i: number;
  ok: boolean;
  bytes: number;
  cancelled: boolean;
  err: string;
}

/**
 * r463：Aria2 单会话批量下载——一次 native 调用里一个会话挂多项并发下
 * （见 aria2_bridge.h 的纪律说明：全程仍只有一个会话，多会话并发是 r461 的死路）。
 * resolve 的是逐项结果（单项失败只记该项、不整批 reject）；reject 只发生在
 * 整批没跑起来（参数非法/native 缺失）。有任一项失败（非取消）时，把会话的
 * aria2 日志尾部记进运行日志一次（与单文件失败同口径，日志是会话共用的一个）。
 * 旧 .so 没有此导出时抛错，调用方据此退回逐片单下路径。
 */
export async function downloadBatch(items: Aria2BatchItem[],
  onProgress?: Aria2BatchProgressCallback, cancelKey?: string,
  onSessionWait?: Aria2SessionWaitCallback,
  fastTimeout?: boolean): Promise<Aria2BatchItemResult[]> {
  if (items.length === 0) {
    return [];
  }
  const fn = (aria2 as Record<string, Object>)['downloadAria2Batch'];
  if (typeof fn !== 'function') {
    throw new Error('Aria2 批量下载不可用（native 无此导出）');
  }
  // r473：占用记账（与 download 系共用计数，见 aria2SessionEnter）。
  const track: Aria2SessionTrack = aria2SessionEnter(onSessionWait);
  const wrappedProgress: Aria2BatchProgressCallback =
    (index: number, completed: number, total: number): void => {
      track.firstProgress();
      if (onProgress) {
        onProgress(index, completed, total);
      }
    };
  const urls: string[] = items.map((it: Aria2BatchItem): string => it.url);
  const outs: string[] = items.map((it: Aria2BatchItem): string => it.outPath);
  const headersArr: string[] = items.map((it: Aria2BatchItem): string => headersToString(it.headers));
  const ranges: string[] = items.map((it: Aria2BatchItem): string => it.range);
  let json: string;
  try {
    json = await (fn as (urls: string[], outs: string[], headers: string[], ranges: string[],
      options: string, onProgress?: Aria2BatchProgressCallback,
      cancelKey?: string) => Promise<string>)(urls, outs, headersArr, ranges,
      fastTimeout ? optionsWithFastTimeout(SettingsStore.getInstance().aria2OptionsString())
        : SettingsStore.getInstance().aria2OptionsString(),
      wrappedProgress, cancelKey ?? '');
  } catch (e) {
    dumpAria2LogTail(items[0].outPath);
    throw e instanceof Error ? e : new Error(`${e}`);
  } finally {
    logTlsShapingInfoOnce();
    track.leave();
  }
  const parsed: Aria2BatchResultJson[] = JSON.parse(json) as Aria2BatchResultJson[];
  const out: Aria2BatchItemResult[] = items.map((): Aria2BatchItemResult =>
    ({ ok: false, error: 'Aria2 批量下载无结果', cancelled: false }));
  let anyFailed: boolean = false;
  for (const r of parsed) {
    if (r.i >= 0 && r.i < out.length) {
      out[r.i] = { ok: r.ok, error: r.err ?? '', cancelled: r.cancelled };
      if (!r.ok && !r.cancelled) {
        anyFailed = true;
      }
    }
  }
  if (anyFailed) {
    dumpAria2LogTail(items[0].outPath);
  }
  return out;
}

/**
 * r456：按取消键中断在途的 Aria2 下载（HLS 暂停/取消任务时用）。
 * 同步、立即返回：native 侧只置标志，下载线程在自己的轮询里（≲1 秒）摘除下载。
 * 没有同键下载在跑时是空操作；native 不支持（旧 .so 无此导出）时静默忽略——
 * 调用方的暂停标志仍会在分片边界兜底停下，只是慢一拍。
 */
export function cancelDownload(cancelKey: string): void {
  if (cancelKey.length === 0) {
    return;
  }
  try {
    aria2.cancelAria2Download(cancelKey);
  } catch (e) {
    // 忽略：见函数说明
  }
}

/** r456：这个错误是不是“被取消”（native 返回 ARIA2_CANCELLED 码、原因串带同名标记）。 */
export function isAria2Cancelled(e: Object | string): boolean {
  const msg: string = e instanceof Error ? e.message : `${e}`;
  return msg.indexOf('ARIA2_CANCELLED') >= 0;
}

/**
 * 审查表 aria2_bridge:628 闭环：native 日志已改应用私有目录唯一临时文件，
 * 失败原因由 native 抠进错误信息后自删。ArkTS 不再拼下载目录固定名 aria2.log
 * 读取/删除，避免误删用户同名文件；本函数保留为空操作兼容既有调用点。
 */
function dumpAria2LogTail(outPath: string): void {
  void outPath;
}

/** 调 native 下载；失败时先把 aria2 日志尾部记进运行日志、删掉日志文件，再把原错抛回。 */
async function downloadOrThrow(url: string, outPath: string,
  headers: Record<string, string>, range?: string,
  onProgress?: Aria2ProgressCallback, cancelKey?: string,
  onSessionWait?: Aria2SessionWaitCallback, perTaskLimitKBps?: number,
  parallelSmallStream?: boolean, fastTimeout?: boolean,
  resumePartial?: boolean, singleConnection?: boolean,
  connectionLimit?: number, retryWaitSec?: number): Promise<void> {
  // r473：占用记账——本调用在途期间计数在册（fetchArrayBuffer/fetchBytes
  // 也经此路，一并计入占用，但它们不带等待回调、不报等待）。
  const track: Aria2SessionTrack = aria2SessionEnter(onSessionWait);
  // r936：记下 aria2 自报的 completedLength/totalLength 最大值，供
  // 完成事件核对（native 只认 DOWNLOAD_COMPLETE 状态就报成功，服务器
  // 提前断流时 aria2 也可能误判完成、completed 远小于 total）。
  let lastCompleted: number = -1;
  let maxTotal: number = -1;
  // 进度统一过一层包装：首次进度先翻等待标记，再透传给调用方原回调
  // （原回调为空也要挂包装，否则等待无从翻回）。
  const wrappedProgress: Aria2ProgressCallback =
    (completed: number, total: number): void => {
      track.firstProgress();
      if (completed > lastCompleted) {
        lastCompleted = completed;
      }
      if (total > maxTotal) {
        maxTotal = total;
      }
      if (onProgress) {
        onProgress(completed, total);
      }
    };
  try {
    // r599：googlevideo（YouTube 流）强制 IPv4——用户 IPv6 出口段被 googlevideo
    // 网络层封禁（HEAD 探测与 aria2 双双 403），disable-ipv6 让它只走 IPv4 A 记录，
    // 与已强制 IPv4 的 player 请求同出口族（URL 里的 ip= 是签名的一部分，须同族）。
    const forceIPv4: boolean = url.indexOf('googlevideo.com') >= 0;
    // r491：单任务限速只改 max-download-limit 一行，其余选项与全局口径逐字一致
    let baseOptions: string = SettingsStore.getInstance().aria2OptionsString(forceIPv4);
    // r604（真因修复）：YouTube 音频必须和视频一样「分片并发」，绝不能单连接。
    // r603 真机日志（00:08~00:09）第一次带进度地证实：音频其实在正常下载，
    // 但只有 32KB/s——9.5MB 需约 300s。视频 234MB 却 52s 下完（≈4.5MB/s），
    // 唯一差异：视频 234MB>min-split-size(20M) 触发 16 分片并发，音频 9.5MB<20M
    // 不分片 + r603 强制 split=1 → googlevideo 单连接限速 ~32KB/s。
    // 修法：把 min-split-size 降到 1M，让 9.5MB 音频同样切成多片并发下载；
    // split/max-connection/timeout/max-tries 全部恢复并发默认，不再单连接。
    if (parallelSmallStream) {
      baseOptions = baseOptions.split('\n').map((line: string): string => {
        if (line.startsWith('min-split-size=')) {
          return 'min-split-size=1M';
        }
        return line;
      }).join('\n');
    }
    let options: string = (perTaskLimitKBps !== undefined && perTaskLimitKBps > 0)
      ? optionsWithPerTaskLimit(baseOptions, perTaskLimitKBps) : baseOptions;
    if (fastTimeout) {
      options = optionsWithFastTimeout(options);
    }
    if (resumePartial) {
      options = optionsWithResumePartial(options);
    }
    if (singleConnection) {
      options = optionsWithSingleConnection(options);
    }
    // r887：慢速降连接上限（单连接路已是 1，不重复压）
    if (!singleConnection && connectionLimit !== undefined && connectionLimit > 0) {
      options = optionsWithConnectionLimit(options, connectionLimit,
        retryWaitSec ?? 0);
    }
    if (forceIPv4) {
      logInfo('Aria2 对该任务强制 IPv4（googlevideo 出口 IPv6 被封，r599）');
    }
    await aria2.downloadAria2(url, outPath, headersToString(headers), range ?? '',
      options, wrappedProgress, cancelKey ?? '');
    // r936：完成事件核对——整文件下载（无 Range）且 aria2 报过
    // totalLength 时，落盘大小必须达到 totalLength，否则是提前断流
    // 被误判完成：抛短读错误，半成品保留由调用方续传/重试，绝不
    // 按成功返回。只比落盘大小不比 lastCompleted：进度回调约
    // 200ms 一报且无保证的末报，正常下完时 lastCompleted 可能滞后
    // 于实际落盘，拿它判会误杀；落盘已达总量即放行。totalLength
    // 从未报过（未知总量）不误杀；Range 分片的 totalLength 口径
    // 不明（可能是整文件），不进核对，分片长度由调用方自查。
    if ((range === undefined || range.length === 0) && maxTotal > 0) {
      let landedSize: number = -1;
      try {
        landedSize = fs.statSync(outPath).size;
      } catch (e) {
        landedSize = -1;
      }
      if (landedSize >= 0 && landedSize < maxTotal) {
        logWarn(`[r936] 大小不一致 downloaded=${landedSize} total=${maxTotal} ` +
          `判失败重试（aria2 完成事件核对 completedLength=${lastCompleted} ` +
          `totalLength=${maxTotal}）`);
        throw new Error(`SHORT_READ: Aria2 下载不完整（已下 ${landedSize}，` +
          `总大小 ${maxTotal}），保留半成品续传重试`);
      }
    }
  } catch (e) {
    dumpAria2LogTail(outPath);
    // ArkTS 不允许 throw 任意类型：是 Error 就原样抛，否则包成 Error（HlsDownloader 同款写法）。
    throw e instanceof Error ? e : new Error(`${e}`);
  } finally {
    logTlsShapingInfoOnce();
    track.leave();
  }
}

/** Aria2 拉文本（清单）：下到 tmpPath，读成字符串，删临时文件。 */
export async function fetchText(url: string, headers: Record<string, string>,
  tmpPath: string, cancelKey?: string, fastTimeout?: boolean): Promise<string> {
  try {
    await downloadOrThrow(url, tmpPath, headers, '', undefined, cancelKey,
      undefined, undefined, undefined, fastTimeout);
    const stat: fs.Stat = fs.statSync(tmpPath);
    if (stat.size <= 0) {
      throw new Error('Aria2 拉到的文件是空的');
    }
    return fs.readTextSync(tmpPath);
  } finally {
    try {
      fs.unlinkSync(tmpPath);
    } catch (e) {
      // 临时文件删不掉也不阻塞
    }
  }
}

/**
 * Aria2 拉二进制（分片/密钥/初始化分片）：下到 tmpPath，读成 ArrayBuffer，删临时文件。
 * range 为 "start-end" 时只取该区间（BYTERANGE 分片用；aria2 内部发 Range 请求头）。
 * r253：可选 onProgress，下载进行中约每 200ms 报一次进度。
 */
export async function fetchArrayBuffer(url: string, headers: Record<string, string>,
  tmpPath: string, range?: string, onProgress?: Aria2ProgressCallback,
  cancelKey?: string, fastTimeout?: boolean): Promise<ArrayBuffer> {
  try {
    await downloadOrThrow(url, tmpPath, headers, range, onProgress, cancelKey,
      undefined, undefined, undefined, fastTimeout);
    const stat: fs.Stat = fs.statSync(tmpPath);
    if (stat.size <= 0) {
      throw new Error('Aria2 拉到的文件是空的');
    }
    const f: fs.File = fs.openSync(tmpPath, fs.OpenMode.READ_ONLY);
    try {
      const buf: ArrayBuffer = new ArrayBuffer(stat.size);
      fs.readSync(f.fd, buf);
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

/** Aria2 拉文本并返回字节（解密密钥等要原始字节时用，不经过 TextDecoder）。 */
export async function fetchBytes(url: string, headers: Record<string, string>,
  tmpPath: string, range?: string, cancelKey?: string,
  fastTimeout?: boolean): Promise<Uint8Array> {
  const buf: ArrayBuffer = await fetchArrayBuffer(url, headers, tmpPath, range, undefined,
    cancelKey, fastTimeout);
  return new Uint8Array(buf);
}
