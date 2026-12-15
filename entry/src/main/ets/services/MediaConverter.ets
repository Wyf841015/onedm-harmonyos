/**
 * 媒体转码（原创实现）
 * 对应原 1DM 的 FFmpeg 转码功能（convert_ts_files / merge_video / 提取音频）：
 * - TS 转 MP4：先走 FFmpeg 流复制重封装（不重编码，快且无损）；失败再退回系统
 *   AVTranscoder（重编码）。FFmpeg 模块不可用（.so 缺失/加载失败）时也直接走系统转码。
 *   r156 诊断结论：.so 加载没问题（“模块已加载”出现），r156 无新崩溃，系统转码成功；
 *   闪退在 FFmpeg 重封装执行里。r157 重新启用重封装，native 加里程碑追踪（写进
 *   ffmpeg-trace.txt，启动时倒进日志）定位崩溃点。
 * - 提取音频：系统 AVTranscoder（只留音轨，转成 M4A），不变。
 * - 音视频合并：FFmpeg（流复制），之前明确不支持，系统转码做不了，没有兜底。
 * 注意：FFmpeg 重封装是无损的（流复制），画质/音质与原文件一致；系统转码是重新编码，
 * 画质/音质取决于码率设置。
 */
import fs from '@ohos.file.fs';
import statfs from '@ohos.file.statvfs';
import media from '@ohos.multimedia.media';
import { logInfo, logWarn } from '../utils/Logger';
import { taskpool } from '@kit.ArkTS';
import {
  TsRepairResult, findTsSyncCandidatesTask, repairTextRoundTripTask
} from './TsRepairWorker';

/** 转码进度回调：已写出字节数、源文件字节数、已用毫秒（用输出文件大小轮询估算） */
type TranscodeProgress = (dstSize: number, srcSize: number, elapsedMs: number) => void;

/** FFmpeg 桥接的函数形状（与 services/FfmpegBridge.ets 对应）。 */
interface FfmpegBridge {
  remux: (input: string, output: string, offset: number, maxBytes: number,
    faststart: boolean) => Promise<void>;
  merge: (video: string, audio: string, output: string) => Promise<void>;
  downloadHls: (url: string, output: string, headers: string) => Promise<void>;
  setTracePath: (path: string) => void;
}

export class MediaConverter {
  /** r157：重新启用，native 里程碑追踪定位崩溃点。 */
  private static readonly FFMPEG_REMUX_ENABLED = true;
  /** FFmpeg 桥接：undefined=还没试过加载，null=加载失败（走系统转码），对象=可用。 */
  private static ffmpegBridge: FfmpegBridge | null | undefined = undefined;
  /** r157 native 追踪文件路径（filesDir/ffmpeg-trace.txt），EntryAbility.onCreate 里设。 */
  private static tracePath: string = '';

  /** r157：记下 native 追踪文件路径（只存路径，不触发 .so 加载；getFfmpeg 加载成功后才传给 native）。 */
  static setTracePath(path: string): void {
    MediaConverter.tracePath = path;
  }

  /** r157：启动时把上次 FFmpeg 重封装留下的 native 里程碑倒进内存日志，然后清空文件（照着 MountTrace.loadIntoMemory 的做法）。
   * r559：回放侧过滤，防日志刷屏。native 追踪文件原件不变（计数行仍每 200 包一行全量落盘）；
   * 只是倒进运行日志时精选：正常结束的会话只打一行摘要，异常结束的会话保留关键事件行 +
   * 末计数行。r571 回放总行数硬上限 30 行（含表头），防挤掉崩溃段。
   * 回放的本意是崩溃取证，正常结束整份重播只会把诊断行挤出 2MB 滚动日志。 */
  static loadTraceIntoMemory(): void {
    if (MediaConverter.tracePath.length === 0) {
      return;
    }
    try {
      if (!fs.accessSync(MediaConverter.tracePath)) {
        return;
      }
      const text: string = fs.readTextSync(MediaConverter.tracePath);
      const lines: string[] = [];
      for (const raw of text.split('\n')) {
        const l: string = raw.trim();
        if (l.length > 0) {
          lines.push(l);
        }
      }
      if (lines.length === 0) {
        return;
      }
      const replay: string[] = MediaConverter.buildTraceReplay(lines);
      logInfo(`发现 ${lines.length} 条 FFmpeg 追踪记录（回放过滤后 ${replay.length} 条）`);
      for (const l of replay) {
        logInfo(l);
      }
      const file = fs.openSync(MediaConverter.tracePath, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      fs.closeSync(file);
    } catch (e) {
      // 读不到算空
    }
  }

  /** r559：把追踪行按会话（remux/merge/downloadHls 开始行）切段，逐段生成回放行，最后套总行数硬上限。 */
  private static buildTraceReplay(lines: string[]): string[] {
    const segments: string[][] = [];
    let current: string[] = [];
    for (const l of lines) {
      if (MediaConverter.isTraceSessionStart(l) && current.length > 0) {
        segments.push(current);
        current = [];
      }
      current.push(l);
    }
    if (current.length > 0) {
      segments.push(current);
    }
    const out: string[] = [];
    for (const seg of segments) {
      if (MediaConverter.traceSegmentEndedNormally(seg)) {
        out.push(MediaConverter.summarizeTraceSegment(seg));
      } else {
        for (const l of MediaConverter.filterAbnormalTraceSegment(seg)) {
          out.push(`上次 FFmpeg 追踪: ${l}`);
        }
      }
    }
    // r571 硬上限：回放行（不含表头）最多 29 行（连表头 30 行）——旧口径 148 行
    // 回放把崩溃段挤出 800 条内存缓冲/导出，重启后看不到崩溃前最后一行。
    const cap: number = 29;
    if (out.length <= cap) {
      return out;
    }
    const headCount: number = 10;
    const tailCount: number = cap - headCount - 1;
    const omitted: number = out.length - headCount - tailCount;
    const capped: string[] = [];
    for (let i = 0; i < headCount; i++) {
      capped.push(out[i]);
    }
    capped.push(`上次 FFmpeg 追踪: ……（回放超限，省略中间 ${omitted} 行）`);
    for (let i = out.length - tailCount; i < out.length; i++) {
      capped.push(out[i]);
    }
    return capped;
  }

  private static isTraceSessionStart(l: string): boolean {
    return l.indexOf('remux 开始') >= 0 || l.indexOf('merge 开始') >= 0 ||
      l.indexOf('downloadHls 开始') >= 0;
  }

  private static traceSegmentEndedNormally(seg: string[]): boolean {
    for (const l of seg) {
      if (l.indexOf('正常结束') >= 0 || l.indexOf('downloadHls 成功') >= 0) {
        return true;
      }
    }
    return false;
  }

  /** r559：正常结束会话的一行摘要：时间 + 类型 + 文件 + 总包数（有才写）+ 正常结束。 */
  private static summarizeTraceSegment(seg: string[]): string {
    const first: string = seg.length > 0 ? seg[0] : '';
    let time: string = '';
    if (first.length >= 14 && first.charAt(2) === '-' && first.charAt(5) === ' ' &&
      first.charAt(8) === ':' && first.charAt(11) === ':') {
      time = first.substring(0, 14);
    }
    let kind: string = 'FFmpeg';
    if (first.indexOf('remux ') >= 0) {
      kind = 'remux';
    } else if (first.indexOf('merge ') >= 0) {
      kind = 'merge';
    } else if (first.indexOf('downloadHls ') >= 0) {
      kind = 'downloadHls';
    }
    let file: string = MediaConverter.traceFieldBasename(first, 'input=', ' output=');
    if (file.length === 0) {
      file = MediaConverter.traceFieldBasename(first, 'video=', ' audio=');
    }
    if (file.length === 0) {
      file = MediaConverter.traceFieldBasename(first, 'url=', ' output=');
    }
    let totalPackets: number = -1;
    for (const l of seg) {
      const n: number = MediaConverter.traceNumberAfter(l, '读完，共 ');
      if (n >= 0) {
        totalPackets = n;
      }
    }
    let summary: string = '上次 FFmpeg 追踪摘要:';
    if (time.length > 0) {
      summary += ` ${time}`;
    }
    summary += ` ${kind}`;
    if (file.length > 0) {
      summary += ` ${file}`;
    }
    if (totalPackets >= 0) {
      summary += ` 共 ${totalPackets} 包`;
    }
    summary += ` 正常结束（原始 ${seg.length} 行，计数行已省略）`;
    return summary;
  }

  /** r559/r571：异常结束会话的回放过滤：事件行全留，计数行只留末行；
   * 仍超 24 行时保留开头关键行 + 尾部，中间注明省略。 */
  private static filterAbnormalTraceSegment(seg: string[]): string[] {
    let lastCountIndex: number = -1;
    for (let i = 0; i < seg.length; i++) {
      const n: number = MediaConverter.traceNumberAfter(seg[i], '已读 ');
      if (n >= 0 && seg[i].indexOf(' 包') >= 0) {
        lastCountIndex = i;
      }
    }
    // r571：计数行只留最后一行（进度到哪了），事件行全留待总上限裁剪
    const kept: string[] = [];
    for (let i = 0; i < seg.length; i++) {
      const n: number = MediaConverter.traceNumberAfter(seg[i], '已读 ');
      const isCountLine: boolean = n >= 0 && seg[i].indexOf(' 包') >= 0;
      if (!isCountLine || i === lastCountIndex) {
        kept.push(seg[i]);
      }
    }
    const segCap: number = 24;
    if (kept.length <= segCap) {
      return kept;
    }
    const headCount: number = 8;
    const tailCount: number = segCap - headCount - 1;
    const omitted: number = kept.length - headCount - tailCount;
    const capped: string[] = [];
    for (let i = 0; i < headCount; i++) {
      capped.push(kept[i]);
    }
    capped.push(`……（异常追踪回放超限，省略中间 ${omitted} 行）`);
    for (let i = kept.length - tailCount; i < kept.length; i++) {
      capped.push(kept[i]);
    }
    return capped;
  }

  /** 取 marker 之后紧跟的整数（无则 -1）。 */
  private static traceNumberAfter(l: string, marker: string): number {
    const idx: number = l.indexOf(marker);
    if (idx < 0) {
      return -1;
    }
    let value: number = -1;
    for (let i = idx + marker.length; i < l.length; i++) {
      const c: string = l.charAt(i);
      if (c >= '0' && c <= '9') {
        value = (value < 0 ? 0 : value) * 10 + (c.charCodeAt(0) - 48);
      } else {
        break;
      }
    }
    return value;
  }

  /** 取 startKey 与 endKey 之间的字段值并只留文件名部分（无则空串）。 */
  private static traceFieldBasename(l: string, startKey: string, endKey: string): string {
    const idx: number = l.indexOf(startKey);
    if (idx < 0) {
      return '';
    }
    let rest: string = l.substring(idx + startKey.length);
    const endIdx: number = rest.indexOf(endKey);
    if (endIdx >= 0) {
      rest = rest.substring(0, endIdx);
    }
    rest = rest.trim();
    const slash: number = rest.lastIndexOf('/');
    if (slash >= 0 && slash + 1 < rest.length) {
      rest = rest.substring(slash + 1);
    }
    return rest;
  }

  /** 懒加载 FFmpeg 桥接（动态 import，.so 缺失/加载失败时返回 null，不抛错）。 */
  private static async getFfmpeg(): Promise<FfmpegBridge | null> {
    if (MediaConverter.ffmpegBridge !== undefined) {
      return MediaConverter.ffmpegBridge;
    }
    try {
      logInfo('FFmpeg: 开始加载模块');
      // 动态 import 的返回类型就是 FfmpegBridge 模块的命名空间类型
      // （remux/merge 签名与 FfmpegBridge 接口一致），直接赋值，不用 as unknown
      //（ArkTS 禁 unknown）。
      const mod: FfmpegBridge = await import('./FfmpegBridge');
      logInfo('FFmpeg: 模块已加载');
      if (MediaConverter.tracePath.length > 0) {
        try {
          mod.setTracePath(MediaConverter.tracePath);
        } catch (e) {
          // 设不上就算了，不影响重封装
        }
      }
      MediaConverter.ffmpegBridge = mod;
      return mod;
    } catch (e) {
      logWarn(`FFmpeg 模块不可用，走系统转码: ${(e as Error).message}`);
      MediaConverter.ffmpegBridge = null;
      return null;
    }
  }

  /** 把一个 TS（或其它视频）文件转成 MP4，返回输出路径。
   * 先试 FFmpeg 流复制重封装（快、无损），失败再退回系统 AVTranscoder（重编码）。
   * r568：重封装前先嗅探文件头并打日志（格式判定 + 头 64 字节 hex + 大小）——
   * 2026-12-11 FC2 973 片拼完重封装报 Invalid data、系统转码 Prepare 也失败，
   * 无头字节证据无法定性（fMP4 无 init / 加密未解 / 头部混入坏片都长这样）。
   * 重封装失败时按 TS 同步字节扫描定位有效同步点，裁掉坏头生成临时文件重试
   * （至多 3 个候选点，优先带 PAT 的同步点）；仍失败才退系统转码，
   * 失败日志带头 hex 与大小供下次定性。native 侧 probesize 已 10MB（cpp 红线
   * 不动），容错全在 ETS 侧做。 */
  static async convertToMp4(srcPath: string, dstPath: string, onProgress?: TranscodeProgress): Promise<string> {
    // r571：入口全程兜底——任何异常转日志后上抛给详情页 toast，不闪退；
    // 修复/裁头两条容错路线各自 try/catch，失败落到下一条而非整单失败。
    try {
      return await MediaConverter.convertToMp4Inner(srcPath, dstPath, onProgress);
    } catch (e) {
      logWarn(`转 MP4 失败: ${(e as Error).message}`);
      throw new Error((e as Error).message);
    }
  }

  private static async convertToMp4Inner(srcPath: string, dstPath: string,
    onProgress?: TranscodeProgress): Promise<string> {
    if (srcPath === dstPath) {
      // 同路径会截断原文件（系统转码打开 dst 即 TRUNC），直接拒绝保原文件
      throw new Error('转 MP4 目标与源文件相同，已保留原文件');
    }
    logInfo(`转 MP4 开始: ${srcPath}`);
    const head: Uint8Array = MediaConverter.readHead(srcPath, 64);
    const srcSize: number = MediaConverter.fileSize(srcPath);
    logInfo(`转 MP4 源文件嗅探: ${MediaConverter.sniffFormat(head)}，大小 ${srcSize} B，头64B=${MediaConverter.toHex(head)}`);
    MediaConverter.ensureFreeSpaceForWrite(dstPath, srcSize, '转 MP4/重封装');
    const bridge: FfmpegBridge | null = await MediaConverter.getFfmpeg();
    if (bridge && MediaConverter.FFMPEG_REMUX_ENABLED) {
      try {
        await MediaConverter.remuxWithProgress(bridge, srcPath, dstPath, onProgress);
        logInfo(`FFmpeg 重封装完成: ${srcPath} -> ${dstPath}`);
        return dstPath;
      } catch (e) {
        logWarn(`FFmpeg 重封装失败: ${(e as Error).message}（源大小 ${srcSize} B，头64B=${MediaConverter.toHex(head)}）`);
        try {
          fs.unlinkSync(dstPath);
        } catch (err) {
          // 忽略
        }
        // 写尾（faststart 二次搬移）失败才降级无 faststart 全量重试一次；
        // 头部写包 -22 与 faststart 无关，不白跑一遍全量，直接落修复/裁头。
        if ((e as Error).message.indexOf('写输出尾失败') >= 0) {
          try {
            logInfo('FFmpeg 写尾失败，降级无 faststart 重试一次');
            await MediaConverter.remuxWithProgress(bridge, srcPath, dstPath, onProgress, 0, 0, false);
            logInfo(`FFmpeg 无 faststart 重封装完成: ${srcPath} -> ${dstPath}`);
            return dstPath;
          } catch (err) {
            logWarn(`FFmpeg 无 faststart 重试仍失败: ${(err as Error).message}`);
            try {
              fs.unlinkSync(dstPath);
            } catch (err2) {
              // 忽略
            }
          }
        }
        // r569：文本往返损坏检测+逆变换修复（旁听/CDP 文本支 cp1252 串被
        // UTF-8 编码写盘，见 SniffBodyCodec.cp1252ByteForCodePoint 注）。
        // 干净分片（uTLS 接管）与损坏分片（旁听抄取）在成品里交错，修复
        // 按区域划分：干净区整段复制，损坏区整区 UTF-8 解码后 cp1252
        // 逆映射（r572 区域级，替代逐包判读）。原文件不覆盖，修复写临时文件。
        let repaired: boolean = false;
        try {
          repaired = await MediaConverter.repairTextRoundTripRemux(
            bridge, srcPath, dstPath, onProgress);
        } catch (err) {
          logWarn(`逆变换修复路线异常，落到裁头重试: ${(err as Error).message}`);
        }
        if (repaired) {
          logInfo(`FFmpeg 逆变换修复重封装完成: ${srcPath} -> ${dstPath}`);
          return dstPath;
        }
        // r568：裁坏头重试——扫描 TS 同步点，逐个候选裁剪到临时文件重封装
        let recovered: boolean = false;
        try {
          recovered = await MediaConverter.remuxTrimmedRetry(bridge, srcPath, dstPath, onProgress);
        } catch (err) {
          logWarn(`裁头重试路线异常，退回系统转码: ${(err as Error).message}`);
        }
        if (recovered) {
          logInfo(`FFmpeg 裁头重试重封装完成: ${srcPath} -> ${dstPath}`);
          return dstPath;
        }
        logWarn('FFmpeg 裁头重试仍失败，退回系统转码');
        try {
          fs.unlinkSync(dstPath);
        } catch (err) {
          // 忽略
        }
      }
    } else if (bridge) {
      logWarn('FFmpeg 重封装已临时禁用（r156 诊断），走系统转码');
    }
    try {
      return await MediaConverter.transcode(srcPath, dstPath, false, onProgress);
    } catch (e) {
      // 系统转码也失败：删半成品 dst（防冒充成品），源 TS 原文件不动，
      // 调用方（自动转码）据异常保留原文件并标记失败。
      logWarn(`系统转码失败，已保留原文件: ${srcPath}`);
      try {
        fs.unlinkSync(dstPath);
      } catch (err) {
        // 忽略
      }
      throw new Error((e as Error).message);
    }
  }

  /** 读文件头 n 字节（读不到返回空）。 */
  private static readHead(path: string, n: number): Uint8Array {
    try {
      const file: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY);
      try {
        const buf: ArrayBuffer = new ArrayBuffer(n);
        const read: number = fs.readSync(file.fd, buf, { length: n });
        return new Uint8Array(buf, 0, Math.max(0, Math.min(read, n)));
      } finally {
        fs.closeSync(file);
      }
    } catch (e) {
      return new Uint8Array(0);
    }
  }

  private static toHex(bytes: Uint8Array): string {
    const digits: string = '0123456789abcdef';
    let out: string = '';
    for (let i: number = 0; i < bytes.length; i++) {
      out += digits.charAt(bytes[i] >> 4) + digits.charAt(bytes[i] & 0x0f);
    }
    return out;
  }

  /** 按文件头判定容器：TS 同步 / MP4 ftyp / fMP4 moof（无 moov 时 FFmpeg 同样报
   * Invalid data）/ 其它（加密未解、错误页等头部无特征）。 */
  private static sniffFormat(head: Uint8Array): string {
    if (head.length >= 4 && head[0] === 0x47) {
      return 'TS（首字节同步 0x47）';
    }
    const tag: string = head.length >= 8
      ? String.fromCharCode(head[4], head[5], head[6], head[7]) : '';
    if (tag === 'ftyp') {
      return 'MP4（ftyp）';
    }
    if (tag === 'moof' || tag === 'styp') {
      return `fMP4 片段（${tag}，可能缺 moov/init）`;
    }
    if (tag === 'moov' || tag === 'mdat' || tag === 'free' || tag === 'skip') {
      return `MP4 box（${tag}）`;
    }
    return '未知容器（头部无 TS/MP4 特征）';
  }

  /** r569 逆变换修复后重封装；r571 检测+修复整段进 TaskPool worker
   * （TsRepairWorker），主线程打阶段日志并轮询临时文件大小报进度——
   * 旧口径主线程同步逐包修复 673MB 文件，UI 冻结被系统杀（真机闪退）。
   * 检测未命中直接返回 false 走原裁头路；修复校验不过放弃、不动原文件。 */
  private static async repairTextRoundTripRemux(bridge: FfmpegBridge, srcPath: string,
    dstPath: string, onProgress?: TranscodeProgress): Promise<boolean> {
    const srcSize: number = MediaConverter.fileSize(srcPath);
    const tmpPath: string = `${dstPath}.repair.ts`;
    logInfo(`文本往返损坏检测开始（后台）: 源大小 ${srcSize} B`);
    const startMs: number = Date.now();
    let lastLoggedMb: number = 0;
    const timerId: number = setInterval(() => {
      try {
        const tmpSize: number = fs.statSync(tmpPath).size;
        const mb: number = Math.floor(tmpSize / (50 * 1024 * 1024));
        if (mb > lastLoggedMb) {
          lastLoggedMb = mb;
          logInfo(`逆变换修复进度: 已写 ${tmpSize} B（源 ${srcSize} B，用时 ` +
            `${Math.floor((Date.now() - startMs) / 1000)}s）`);
        }
        if (onProgress) {
          onProgress(tmpSize, srcSize, Date.now() - startMs);
        }
      } catch (e) {
        // 临时文件还没建出来，跳过这一拍
      }
    }, 2000);
    let r: TsRepairResult;
    try {
      // r570：跳过总量上限 1% 文件大小，超限放弃
      const skipLimit: number = Math.floor(srcSize / 100);
      const res: object = await taskpool.execute(
        new taskpool.Task(repairTextRoundTripTask, srcPath, tmpPath, skipLimit));
      r = res as TsRepairResult;
    } finally {
      clearInterval(timerId);
    }
    try {
      logInfo(`文本往返损坏检测: c2/c3 高位模式最高采样密度 ${(r.density * 100).toFixed(1)}%` +
        `（阈值 3%，${r.detected ? '判定含损坏区' : '未检出'}）`);
      if (!r.detected) {
        return false;
      }
      if (r.regionLog.length > 0) {
        logInfo(r.regionLog);
      }
      if (r.err.length > 0) {
        logWarn(`逆变换修复异常: ${r.err}`);
      }
      if (r.unrepairedOffset >= 0) {
        logWarn(`逆变换修复放弃: 偏移 ${r.unrepairedOffset} 处重同步失败或跳过超限` +
          `（干净包 ${r.cleanPackets}、修复包 ${r.corruptPackets}、无效字节 ${r.invalidBytes}、` +
          `已跳过 ${r.skippedBytes} B/${r.skipCount} 处），原文件未动`);
        return false;
      }
      logInfo(`逆变换修复完成: 干净包 ${r.cleanPackets}、修复包 ${r.corruptPackets}、` +
        `无效字节 ${r.invalidBytes}、跳过 ${r.skippedBytes} B/${r.skipCount} 处，` +
        `修复后大小 ${r.repairedSize} B（原 ${srcSize} B），` +
        `采样同步对齐率 ${(r.syncRate * 100).toFixed(1)}%，用时 ` +
        `${Math.floor((Date.now() - startMs) / 1000)}s`);
      if (r.repairedSize === 0 || r.repairedSize % 188 !== 0 || r.syncRate < 0.99) {
        logWarn('逆变换修复校验不过（大小非 188 整数倍或同步对齐率 <99%），放弃修复文件');
        return false;
      }
      logInfo('逆变换修复文件重封装开始');
      try {
        await MediaConverter.remuxWithProgress(bridge, tmpPath, dstPath, onProgress);
        logInfo('逆变换修复文件重封装成功');
        return true;
      } catch (e) {
        logWarn(`逆变换修复文件重封装仍失败: ${(e as Error).message}`);
        MediaConverter.logPmtStreamTypes(tmpPath);
        try {
          fs.unlinkSync(dstPath);
        } catch (err) {
          // 忽略
        }
        return false;
      }
    } finally {
      try {
        fs.unlinkSync(tmpPath);
      } catch (e) {
        // 忽略
      }
    }
  }

  /** 读文件任意区间（offset 定点读，PMT 解析用）。 */
  private static readRange(path: string, offset: number, length: number): Uint8Array {
    try {
      const file: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY);
      try {
        const buf: ArrayBuffer = new ArrayBuffer(length);
        let got: number = 0;
        while (got < length) {
          const chunk: ArrayBuffer = new ArrayBuffer(Math.min(1024 * 1024, length - got));
          const read: number = fs.readSync(file.fd, chunk,
            { offset: offset + got, length: chunk.byteLength });
          if (read <= 0) {
            break;
          }
          new Uint8Array(buf, got, read).set(new Uint8Array(chunk, 0, read));
          got += read;
        }
        return new Uint8Array(buf, 0, got);
      } finally {
        fs.closeSync(file);
      }
    } catch (e) {
      return new Uint8Array(0);
    }
  }

  /** r569：重封装仍失败时打 PMT 流类型（查 MP4 封装不支持的编码，如
   * HEVC 0x24 需 hvc1 标签、DVB 字幕等；cpp 红线不动，先留证据）。 */
  private static logPmtStreamTypes(path: string): void {
    try {
      const data: Uint8Array = MediaConverter.readRange(path, 0, 1024 * 1024);
      let pmtPid: number = -1;
      const types: string[] = [];
      for (let p: number = 0; p + 188 <= data.length; p += 188) {
        if (data[p] !== 0x47) {
          continue;
        }
        const pid: number = ((data[p + 1] & 0x1F) << 8) | data[p + 2];
        const afc: number = (data[p + 3] >> 4) & 0x03;
        let off: number = p + 4;
        if (afc === 2 || afc === 3) {
          off += 1 + data[off];
        }
        if (off >= p + 188) {
          continue;
        }
        if (pid === 0 && pmtPid < 0) {
          // PAT：pointer_field 后 table_id 0x00，节目条目 4 字节一个
          let q: number = off + 1 + data[off];
          if (q + 12 <= p + 188 && data[q] === 0x00) {
            const secLen: number = ((data[q + 1] & 0x0F) << 8) | data[q + 2];
            const end: number = Math.min(p + 188, q + 3 + secLen - 4);
            q += 8;
            while (q + 4 <= end) {
              const prog: number = (data[q] << 8) | data[q + 1];
              const ppid: number = ((data[q + 2] & 0x1F) << 8) | data[q + 3];
              if (prog !== 0) {
                pmtPid = ppid;
              }
              q += 4;
            }
          }
        } else if (pid === pmtPid && types.length === 0) {
          let q: number = off + 1 + data[off];
          if (q + 12 <= p + 188 && data[q] === 0x02) {
            const secLen: number = ((data[q + 1] & 0x0F) << 8) | data[q + 2];
            const end: number = Math.min(p + 188, q + 3 + secLen - 4);
            const progInfoLen: number = ((data[q + 10] & 0x0F) << 8) | data[q + 11];
            q += 12 + progInfoLen;
            while (q + 5 <= end) {
              const st: number = data[q];
              const epid: number = ((data[q + 1] & 0x1F) << 8) | data[q + 2];
              const esInfoLen: number = ((data[q + 3] & 0x0F) << 8) | data[q + 4];
              types.push(`0x${st.toString(16)}(${MediaConverter.streamTypeName(st)},pid=${epid})`);
              q += 5 + esInfoLen;
            }
          }
        }
        if (types.length > 0) {
          break;
        }
      }
      logInfo(`修复文件 PMT 流类型: ${types.length > 0 ? types.join(' ') : '未解析到（PAT/PMT 不在首 1MB 或已损坏）'}`);
    } catch (e) {
      logWarn(`PMT 流类型解析失败: ${(e as Error).message}`);
    }
  }

  private static streamTypeName(st: number): string {
    switch (st) {
      case 0x1B: return 'H.264';
      case 0x24: return 'HEVC';
      case 0x10: return 'MPEG-4';
      case 0x02: return 'MPEG-2视频';
      case 0x0F: return 'AAC';
      case 0x11: return 'AAC-LATM';
      case 0x03: return 'MP3';
      case 0x04: return 'MP3';
      case 0x06: return '私有/字幕';
      case 0x81: return 'AC-3';
      default: return '未知';
    }
  }

  /** r568 裁头重试（试错成本优化版）：候选升序逐个先小样本探测再全量。
   * 旧口径逐候选整文件复制 2GB + 全量 remux 试错（真机每次 16-28s，
   * 大半是复制）；新口径 bridge 子文件直读偏移（免复制），每候选先取
   * 裁头后前 8MB 试 remux（无 faststart，写小文件），探测不过换下一
   * 候选（秒级），探测通过才跑全量——保住最小裁头量（少丢片头）。
   * 全量失败按错误里的 written= 判定：已写 >32MB 说明坏点在中后段、
   * 裁头救不了，立即放弃剩余候选落系统转码，不再逐个全量试错；
   * written 小（头部仍坏）才继续下一候选。 */
  private static async remuxTrimmedRetry(bridge: FfmpegBridge, srcPath: string, dstPath: string,
    onProgress?: TranscodeProgress): Promise<boolean> {
    logInfo('TS 同步扫描开始（后台）');
    const candRes: object = await taskpool.execute(
      new taskpool.Task(findTsSyncCandidatesTask, srcPath));
    const candidates: number[] = candRes as number[];
    if (candidates.length === 0) {
      logWarn('TS 同步扫描：前 16MB 无有效同步点，文件可能非 TS（fMP4 缺 init/加密未解/内容损坏）');
      return false;
    }
    logInfo(`TS 同步扫描候选点: ${candidates.join(', ')}`);
    const srcSize: number = MediaConverter.fileSize(srcPath);
    const probeBytes: number = 8 * 1024 * 1024;
    const probePath: string = `${dstPath}.probe.mp4`;
    try {
      for (const offset of candidates) {
        if (offset >= srcSize) {
          continue;
        }
        // 剩余长度不超过探测样本时探测即全量，直接跑全量不重复
        if (srcSize - offset > probeBytes) {
          const probeStart: number = Date.now();
          try {
            await bridge.remux(srcPath, probePath, offset, probeBytes, false);
            logInfo(`裁头 ${offset} B 小样本探测通过（${probeBytes} B，用时 ` +
              `${Date.now() - probeStart}ms），跑全量`);
          } catch (e) {
            logWarn(`裁头 ${offset} B 小样本探测失败（用时 ${Date.now() - probeStart}ms）: ` +
              `${(e as Error).message}，换下一候选`);
            continue;
          } finally {
            try {
              fs.unlinkSync(probePath);
            } catch (err) {
              // 忽略
            }
          }
        }
        const fullStart: number = Date.now();
        try {
          logInfo(`裁掉文件头 ${offset} B 后全量重封装（直读偏移，免复制）`);
          await MediaConverter.remuxWithProgress(bridge, srcPath, dstPath, onProgress,
            offset, 0, true);
          logInfo(`裁头 ${offset} B 重封装成功（用时 ` +
            `${Math.floor((Date.now() - fullStart) / 1000)}s）`);
          return true;
        } catch (e) {
          const msg: string = (e as Error).message;
          const written: number = MediaConverter.parseWrittenBytes(msg);
          logWarn(`裁头 ${offset} B 重封装仍失败（用时 ` +
            `${Math.floor((Date.now() - fullStart) / 1000)}s）: ${msg}`);
          try {
            fs.unlinkSync(dstPath);
          } catch (err) {
            // 忽略
          }
          if (written > 32 * 1024 * 1024) {
            logWarn(`裁头全量已写 ${written} B 才失败，坏点在中后段非头部，` +
              '放弃剩余裁头候选，退回系统转码');
            return false;
          }
        }
      }
      return false;
    } finally {
      try {
        fs.unlinkSync(probePath);
      } catch (e) {
        // 忽略
      }
    }
  }

  /** 从 native 错误文本解析 written=<字节>（无则 -1）。 */
  private static parseWrittenBytes(msg: string): number {
    const marker: string = 'written=';
    const idx: number = msg.indexOf(marker);
    if (idx < 0) {
      return -1;
    }
    let value: number = -1;
    for (let i: number = idx + marker.length; i < msg.length; i++) {
      const c: string = msg.charAt(i);
      if (c >= '0' && c <= '9') {
        value = (value < 0 ? 0 : value) * 10 + (c.charCodeAt(0) - 48);
      } else {
        break;
      }
    }
    return value;
  }

  /** 从视频里只提取音频，转成 M4A，返回输出路径（系统转码，不变） */
  static async extractAudio(srcPath: string, dstPath: string, onProgress?: TranscodeProgress): Promise<string> {
    return await MediaConverter.transcode(srcPath, dstPath, true, onProgress);
  }

  /**
   * r598：音视频流复制合并（YouTube 分离流用）。video 是无声 mp4、audio 是 m4a，
   * FFmpeg -c copy 合成有声 mp4，无损、快。FFmpeg 不可用时抛错，由调用方保留无声原文件。
   */
  static async mergeAudioVideo(videoPath: string, audioPath: string, outputPath: string,
    onProgress?: TranscodeProgress): Promise<string> {
    const bridge: FfmpegBridge | null = await MediaConverter.getFfmpeg();
    if (!bridge) {
      throw new Error('FFmpeg 不可用，无法合并音视频');
    }
    const srcSize: number = MediaConverter.fileSize(videoPath) + MediaConverter.fileSize(audioPath);
    MediaConverter.ensureFreeSpaceForWrite(outputPath, srcSize, '音视频合并');
    const startMs: number = Date.now();
    let timerId = -1;
    try {
      if (onProgress) {
        timerId = setInterval(() => {
          try {
            const dstSize: number = MediaConverter.fileSize(outputPath);
            onProgress(dstSize, srcSize, Date.now() - startMs);
          } catch (e) {
            // 输出文件还没建出来，跳过
          }
        }, 500);
      }
      logInfo(`mergeAudioVideo 开始: video=${videoPath} audio=${audioPath}`);
      await bridge.merge(videoPath, audioPath, outputPath);
      logInfo(`mergeAudioVideo 完成: ${outputPath}`);
    } finally {
      if (timerId >= 0) {
        clearInterval(timerId);
      }
    }
    return outputPath;
  }

  /**
   * r634：本地 m3u8 索引 → MP4（SAMPLE-AES 兜底解密+无损转封装）。
   * native 桥无 CLI 参数面：-c copy 与 movflags +faststart 由 remux 本体
   * 固定实现；-allowed_extensions ALL 的等价处理在调用方——本地分片
   * 一律改名标准扩展（.ts/.m4s）落沙箱，HLS demuxer 不会因伪装扩展
   * 拒读。FFmpeg 不可用抛错，调用方回原失败口径。
   */
  static async remuxLocalHls(m3u8Path: string, outputPath: string): Promise<string> {
    const bridge: FfmpegBridge | null = await MediaConverter.getFfmpeg();
    if (!bridge) {
      throw new Error('FFmpeg 不可用，无法走本地清单解密');
    }
    // r636：待处理总量=本地清单同目录分片总大小（清单本身只是索引）。
    let segBytes: number = 0;
    try {
      const segDir: string = m3u8Path.substring(0, m3u8Path.lastIndexOf('/'));
      for (const name of fs.listFileSync(segDir)) {
        segBytes += MediaConverter.fileSize(`${segDir}/${name}`);
      }
    } catch (e) {
      segBytes = 0;
    }
    MediaConverter.ensureFreeSpaceForWrite(outputPath, segBytes, '本地清单解密转封装');
    logInfo(`remuxLocalHls 开始: ${m3u8Path} -> ${outputPath}`);
    await MediaConverter.remuxWithProgress(bridge, m3u8Path, outputPath, undefined, 0, 0, true);
    logInfo(`remuxLocalHls 完成: ${outputPath}`);
    return outputPath;
  }

  /** FFmpeg 重封装（带输出文件大小轮询进度）。offset/maxBytes/faststart
   * 透传 bridge 子文件直读（裁头/探测/降级用），进度分母按实际读长算。 */
  private static async remuxWithProgress(bridge: FfmpegBridge, srcPath: string, dstPath: string,
    onProgress?: TranscodeProgress, offset: number = 0, maxBytes: number = 0,
    faststart: boolean = true): Promise<void> {
    let srcSize: number = MediaConverter.fileSize(srcPath) - offset;
    if (maxBytes > 0 && srcSize > maxBytes) {
      srcSize = maxBytes;
    }
    const startMs: number = Date.now();
    let timerId = -1;
    try {
      if (onProgress) {
        timerId = setInterval(() => {
          try {
            const dstSize: number = fs.statSync(dstPath).size;
            onProgress(dstSize, srcSize, Date.now() - startMs);
          } catch (e) {
            // 读不到就跳过这一次
          }
        }, 500);
      }
      await bridge.remux(srcPath, dstPath, offset, maxBytes, faststart);
    } finally {
      if (timerId >= 0) {
        clearInterval(timerId);
      }
    }
  }

  private static fileSize(path: string): number {
    try {
      return fs.statSync(path).size;
    } catch (e) {
      return 0;
    }
  }

  /** r636：合并/remux/转码落盘前防爆盘——输出所在分区可用空间须大于
   * 待处理总大小*1.2（faststart 二次搬移/临时文件余量），不足抛明确
   * 「存储空间不足（需清理约 XX MB）」拦截，绝不强写坏分片/半成品；
   * statvfs 失败降级放行不误杀。调用方既有 catch 保留原文件口径不变。 */
  static ensureFreeSpaceForWrite(outputPath: string, inputBytes: number, what: string): void {
    if (inputBytes <= 0 || outputPath.length === 0) {
      return;
    }
    const slash: number = outputPath.lastIndexOf('/');
    const probePath: string = slash > 0 ? outputPath.substring(0, slash) : outputPath;
    let freeBytes: number = -1;
    try {
      freeBytes = statfs.getFreeSizeSync(probePath);
    } catch (e) {
      logWarn(`防爆盘(${what})：statvfs 失败，降级放行: ${(e as Error).message}`);
      return;
    }
    if (!Number.isFinite(freeBytes) || freeBytes < 0) {
      return;
    }
    const need: number = Math.floor(inputBytes * 1.2);
    if (freeBytes > need) {
      return;
    }
    const cleanMb: number = Math.ceil((need - freeBytes) / (1024 * 1024));
    throw new Error(`存储空间不足（需清理约 ${cleanMb} MB）：${what}需约 ` +
      `${Math.ceil(need / (1024 * 1024))} MB（含 20% 安全余量），` +
      `当前可用 ${Math.floor(freeBytes / (1024 * 1024))} MB`);
  }

  /**
   * r617：公开的系统重编码入口——把任意可解码容器（WebM/VP9/Opus 等）重编码成
   * H264/AAC 的 MP4。用于 SABR 录制：MSE 分片是 VP9/Opus，FFmpeg -c copy 塞进
   * MP4 后鸿蒙系统播放器不认（完全打不开），必须靠系统 AVTranscoder 重编码。
   * 精简版 FFmpeg 只有 AAC encoder、没有视频 encoder，转不了 VP9→H264，故只能走这条。
   */
  static async transcodeToH264Aac(srcPath: string, dstPath: string,
    onProgress?: TranscodeProgress): Promise<string> {
    logInfo(`transcodeToH264Aac: ${srcPath} -> ${dstPath}`);
    // r619：mediaserver 偶发 Service Died（media 服务被系统回收/重启），错误文案明确
    // 要求「create a new avtranscoder instance again」。这里重建实例重试，最多 3 次，
    // 每次间隔递增，给 mediaserver 重启留出时间。非 died 类错误不重试，直接抛。
    let lastErr: Error = new Error('转码未执行');
    for (let attempt: number = 0; attempt < 3; attempt++) {
      try {
        return await MediaConverter.transcode(srcPath, dstPath, false, onProgress);
      } catch (e) {
        lastErr = e as Error;
        logWarn(`transcodeToH264Aac 第${attempt + 1}次失败: ${lastErr.message}`);
        if (lastErr.message.indexOf('died') < 0 && lastErr.message.indexOf('Service') < 0) {
          throw lastErr;
        }
        if (attempt < 2) {
          await new Promise<void>((resolve: (v: void) => void): void => {
            setTimeout(resolve, 1500 * (attempt + 1));
          });
        }
      }
    }
    throw lastErr;
  }

  private static async transcode(srcPath: string, dstPath: string, audioOnly: boolean,
    onProgress?: TranscodeProgress): Promise<string> {
    // r636：打开 dst 即 TRUNC，防爆盘必须在开文件之前。
    MediaConverter.ensureFreeSpaceForWrite(dstPath, MediaConverter.fileSize(srcPath),
      audioOnly ? '提取音频' : '系统转码');
    const srcFile: fs.File = fs.openSync(srcPath, fs.OpenMode.READ_ONLY);
    const dstFile: fs.File = fs.openSync(dstPath, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    const transcoder: media.AVTranscoder = await media.createAVTranscoder();
    let srcSize = 0;
    try {
      srcSize = fs.statSync(srcPath).size;
    } catch (e) {
      srcSize = 0;
    }
    const startMs: number = Date.now();
    let timerId = -1;
    try {
      transcoder.fdSrc = { fd: srcFile.fd };
      transcoder.fdDst = dstFile.fd;
      const config: media.AVTranscoderConfig = {
        fileFormat: media.ContainerFormatType.CFT_MPEG_4,
        audioCodec: media.CodecMimeType.AUDIO_AAC,
        audioBitrate: 128000
      };
      if (!audioOnly) {
        config.videoCodec = media.CodecMimeType.VIDEO_AVC;
        // 2 Mbps：手机端重新编码 4 Mbps 会长时间满载（明显发热），2 Mbps 在手机屏幕上画质差别很小
        config.videoBitrate = 2000000;
      }
      await transcoder.prepare(config);
      const done: Promise<void> = new Promise<void>((resolve: (v: void) => void, reject: (e: Error) => void) => {
        transcoder.on('complete', () => {
          resolve();
        });
        transcoder.on('error', (err: BusinessError) => {
          reject(new Error(`转码失败: ${err.message}`));
        });
      });
      await transcoder.start();
      // 每 500ms 读一次输出文件大小，推给调用方显示进度
      if (onProgress) {
        timerId = setInterval(() => {
          try {
            const dstSize: number = fs.statSync(dstPath).size;
            onProgress(dstSize, srcSize, Date.now() - startMs);
          } catch (e) {
            // 读不到就跳过这一次
          }
        }, 500);
      }
      await done;
      logInfo(`转码完成: ${srcPath} -> ${dstPath}`);
      return dstPath;
    } catch (e) {
      const msg: string = (e as Error).message;
      logWarn(`转码失败: ${msg}`);
      throw new Error(msg);
    } finally {
      if (timerId >= 0) {
        clearInterval(timerId);
      }
      await transcoder.release();
      fs.closeSync(srcFile);
      fs.closeSync(dstFile);
    }
  }
}
