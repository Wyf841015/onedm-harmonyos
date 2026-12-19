/**
 * r571：TS 文本往返逆变换修复的实现层（TsRepairWorker 的 @Concurrent 入口
 * 只能引用 import 进来的函数，故实现与入口分文件，同 SniffBodyCodec/
 * SniffBodyWorker 既有口径）。日志文本随结果回传主线程打。
 * r572：修复算法改区域级解码（见 repairTextRoundTripFileImpl 注），
 * 替代 r569–r571 逐包网格判读。
 */
import fs from '@ohos.file.fs';
import util from '@ohos.util';
import { cp1252ByteForCodePoint } from './SniffBodyCodec';
import { writeFully } from '../utils/FsIo';
/** 修复任务回传：detected=false 时其余字段无意义。 */
export interface TsRepairResult {
  detected: boolean;
  density: number;
  cleanPackets: number;
  corruptPackets: number;
  invalidBytes: number;
  unrepairedOffset: number;
  skippedBytes: number;
  skipCount: number;
  repairedSize: number;
  syncRate: number;
  regionLog: string;
  err: string;
}

export interface RepairFileResult {
  stats: number[];
  regionLog: string;
  err: string;
}

let repairTempCounter: number = 0;

/** 路径规范化（仅词法层）：统一斜杠、折叠重复斜杠与 ./.. 段，供同文件判定 */
function normalizeFilePath(path: string): string {
  const unified: string = path.trim().replace(/\\/g, '/').replace(/\/+/g, '/');
  const absolute: boolean = unified.startsWith('/');
  const parts: string[] = [];
  for (const seg of unified.split('/')) {
    if (seg.length === 0 || seg === '.') {
      continue;
    }
    if (seg === '..') {
      if (parts.length > 0 && parts[parts.length - 1] !== '..') {
        parts.pop();
      } else if (!absolute) {
        parts.push(seg);
      }
      continue;
    }
    parts.push(seg);
  }
  return (absolute ? '/' : '') + parts.join('/');
}

/** 源/目标是否同一文件：规范化路径相等，或 inode 相同（硬链接/别名路径） */
function sameFilePath(a: string, b: string): boolean {
  if (normalizeFilePath(a) === normalizeFilePath(b)) {
    return true;
  }
  try {
    const inoA: bigint = fs.statSync(a).ino;
    const inoB: bigint = fs.statSync(b).ino;
    return inoA !== BigInt(0) && inoA === inoB;
  } catch (e) {
    return false;
  }
}

/** 在目标同目录生成不冲突的修复临时文件路径（原子提交用） */
function makeRepairTempPath(dstPath: string): string {
  for (let attempt: number = 0; attempt < 32; attempt++) {
    repairTempCounter++;
    const candidate: string = `${dstPath}.repair_${Date.now()}_${repairTempCounter}.tmp`;
    try {
      fs.statSync(candidate);
    } catch (e) {
      return candidate;
    }
  }
  throw new Error('生成修复临时文件路径失败：连续 32 次未找到可用路径');
}

/** 校验临时文件长度后原子替换目标文件 */
function commitRepairTempFile(tmpPath: string, dstPath: string, expectedBytes: number): void {
  const actual: number = fs.statSync(tmpPath).size;
  if (actual !== expectedBytes) {
    throw new Error(`TS 临时文件长度不符: 实际 ${actual}，预期 ${expectedBytes}`);
  }
  fs.renameSync(tmpPath, dstPath);
}

/** 按区域表计算修复输出的预期总字节数 */
function expectedRepairBytes(regTypes: number[], regStarts: number[],
  regEnds: number[], regEmitLens: number[]): number {
  let total: number = 0;
  for (let i: number = 0; i < regTypes.length; i++) {
    if (regTypes[i] === 0) {
      total += regEnds[i] - regStarts[i];
    } else if (regTypes[i] === 1) {
      total += regEmitLens[i];
    }
  }
  return total;
}


export function fileSizeImpl(path: string): number {
  try {
    return fs.statSync(path).size;
  } catch (e) {
    return 0;
  }
}

/** r568：扫描文件前 16MB 找 TS 同步候选点（0x47 且 +188/+376 处同为 0x47），
 * 优先带 PAT（PID 0）的候选。同步点为 0（文件头本身对齐）时不返回 0，
 * 返回更深处的 PAT 点——头对齐却 Invalid data 多半是首段内容坏/加密，
 * 跳过一段再试。
 * 候选选取改几何间隔（旧口径取最浅 3 个、至少隔 256KB，SSIS-477 两次
 * 候选都是 188/389339/708508；坏区超过 708KB 时无更深候选可试，整单
 * 落系统转码）：按目标深度 [0, 256K, 768K, 2M, 4M, 8M, 12M] 各取第一个
 * 不小于目标的 PAT 点，去重后升序返回（至多 7 个）。调用方先逐个小样本
 * 探测、只对探测通过的最小偏移跑全量，深候选不增加全量试错成本。 */
export function findTsSyncCandidatesImpl(path: string): number[] {
  const scanLimit: number = 16 * 1024 * 1024;
  let data: Uint8Array;
  try {
    const file: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY);
    try {
      const size: number = Math.min(fileSizeImpl(path), scanLimit);
      const buf: ArrayBuffer = new ArrayBuffer(size);
      let got: number = 0;
      while (got < size) {
        const chunk: ArrayBuffer = new ArrayBuffer(Math.min(1024 * 1024, size - got));
        const read: number = fs.readSync(file.fd, chunk, { length: chunk.byteLength });
        if (read <= 0) {
          break;
        }
        new Uint8Array(buf, got, read).set(new Uint8Array(chunk, 0, read));
        got += read;
      }
      data = new Uint8Array(buf, 0, got);
    } finally {
      fs.closeSync(file);
    }
  } catch (e) {
    return [];
  }
  const patPoints: number[] = [];
  const syncPoints: number[] = [];
  for (let i: number = 0; i + 376 < data.length; i++) {
    if (data[i] !== 0x47 || data[i + 188] !== 0x47 || data[i + 376] !== 0x47) {
      continue;
    }
    // 同步对齐后按 188 步进找 PAT（PID 0x0000）：接下来 64 个包内出现即算带 PAT
    let hasPat: boolean = false;
    for (let p: number = i; p + 188 <= data.length && p < i + 188 * 64; p += 188) {
      if (data[p] === 0x47 && (data[p + 1] & 0x1f) === 0 && data[p + 2] === 0) {
        hasPat = true;
        break;
      }
    }
    if (hasPat) {
      patPoints.push(i);
    } else {
      syncPoints.push(i);
    }
    // 跳到本对齐相位的下一包，避免同一相位逐字节重复命中
    i += 187;
  }
  const targets: number[] = [0, 256 * 1024, 768 * 1024, 2 * 1024 * 1024,
    4 * 1024 * 1024, 8 * 1024 * 1024, 12 * 1024 * 1024];
  const picked: number[] = [];
  const consider = (points: number[]): void => {
    for (const target of targets) {
      if (picked.length >= targets.length) {
        return;
      }
      for (const pt of points) {
        if (pt > 0 && pt >= target && !picked.includes(pt)) {
          picked.push(pt);
          break;
        }
      }
    }
  };
  consider(patPoints);
  if (picked.length === 0) {
    consider(syncPoints);
  }
  picked.sort((a: number, b: number) => a - b);
  return picked;
}

/** 把 srcPath 从 offset 起流式复制到 dstPath（裁坏头用，1MB 分块）。
 * 完整写循环防短写；失败删除残缺目标，不留半成品冒充成功。 */
export function copyFromOffsetImpl(srcPath: string, offset: number, dstPath: string): boolean {
  if (!Number.isFinite(offset) || !Number.isInteger(offset) || offset < 0) {
    return false;
  }
  let src: fs.File | null = null;
  let dst: fs.File | null = null;
  try {
    const size: number = fs.statSync(srcPath).size;
    if (offset > size) {
      return false;
    }
    src = fs.openSync(srcPath, fs.OpenMode.READ_ONLY);
    try {
      dst = fs.openSync(dstPath,
        fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      let pos: number = offset;
      while (pos < size) {
        const want: number = Math.min(1024 * 1024, size - pos);
        const chunk: ArrayBuffer = new ArrayBuffer(want);
        const read: number = fs.readSync(src.fd, chunk, { offset: pos, length: want });
        if (read <= 0) {
          throw new Error(`TS 裁头复制提前 EOF: ${pos}/${size}`);
        }
        writeFully(dst.fd, chunk, read);
        pos += read;
      }
      return true;
    } finally {
      if (dst !== null) {
        try {
          fs.closeSync(dst);
        } catch (e) {
          // 忽略
        }
      }
    }
  } catch (e) {
    try {
      fs.unlinkSync(dstPath);
    } catch (err) {
      // 目标可能尚未创建
    }
    return false;
  } finally {
    if (src !== null) {
      try {
        fs.closeSync(src);
      } catch (e) {
        // 忽略
      }
    }
  }
}

/** r569：采样检测文本往返损坏：c2/c3 高位模式（UTF-8 化后的 cp1252
 * 高位字节）密度。损坏区模式起始字节约占四分之一，干净 TS 随机命中
 * 约 0.2%；头/中/尾三采样任一密度 >3% 即判定含损坏区。 */
export function detectTextRoundTripDensity(path: string, size: number): number {
  const sampleLen: number = 256 * 1024;
  const offsets: number[] = [0,
    Math.max(0, Math.floor(size / 2) - Math.floor(sampleLen / 2)),
    Math.max(0, size - sampleLen)];
  let maxDensity: number = 0;
  for (const off of offsets) {
    const data: Uint8Array = readRangeImpl(path, off, sampleLen);
    const expected: number = Math.min(sampleLen, Math.max(0, size - off));
    if (data.length < expected) {
      throw new Error(`TS 损坏检测采样读取不完整: offset=${off} got=${data.length}/${expected}`);
    }
    if (data.length < 1024) {
      continue;
    }
    let hits: number = 0;
    for (let i: number = 0; i + 1 < data.length; i++) {
      const b: number = data[i];
      if ((b === 0xC2 || b === 0xC3) && data[i + 1] >= 0x80 && data[i + 1] <= 0xBF) {
        hits++;
        i++;
      } else if (b === 0xE2 && data[i + 1] === 0x80 && i + 2 < data.length) {
        hits++;
        i += 2;
      }
    }
    const density: number = hits / data.length;
    if (density > maxDensity) {
      maxDensity = density;
    }
  }
  return maxDensity;
}

/** 读文件任意区间（r571：offset 定点读；旧口径顺序跳读，中/尾采样要白读
 * 数百 MB，是主线程冻结的组成部分）。 */
function readRangeImpl(path: string, offset: number, length: number): Uint8Array {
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

/** 采样同步对齐率：头/中/尾各取 100 个包位（偏移向下对齐 188）数同步字节。 */
export function sampleSyncRateImpl(path: string, size: number): number {
  if (size < 188) {
    return 0;
  }
  const packets: number = Math.floor(size / 188);
  const starts: number[] = [0, Math.max(0, Math.floor(packets / 2) - 50),
    Math.max(0, packets - 100)];
  let hits: number = 0;
  let total: number = 0;
  for (const startPkt of starts) {
    const data: Uint8Array = readRangeImpl(path, startPkt * 188, 188 * 100);
    const n: number = Math.min(100, Math.floor(data.length / 188));
    for (let k: number = 0; k < n; k++) {
      total++;
      if (data[k * 188] === 0x47) {
        hits++;
      }
    }
  }
  return total > 0 ? hits / total : 0;
}

/**
 * r572：区域级解码修复（替代 r569–r571 逐包网格判读）。
 *
 * 真机证据（2026-12-11 12:45–12:54，r571）：逐包判读对真实损坏段
 * 基本修不动——区域图修复区仅 3.0MB、跳过 5.4MB/9 处，偏移
 * 345,319,695 处重同步失败整单放弃；673MB 修复耗时 7 分多钟
 * （每包前瞻解码分配 + 逐字节 writer.put，干净区 335MB 全是逐字节写）。
 *
 * 区域级口径：损坏区本质是 cp1252 字符串的 UTF-8 编码，整区用
 * util.TextDecoder 流式解码（stream 处理分块边界多字节截断）→ 码点
 * 逐字 cp1252 逆映射（€/弯引号表、U+FFFD 等无法映射占位 1 字节）→
 * 字节流；干净区整段流式复制。区域划分两遍：
 * 第一遍扫描映射区域——干净段靠 188 对齐同步连续 ≥20 包判定，段间
 * 即损坏区（文件头损坏区从 0 起）；干净段尾同步断裂处向后回溯至多
 * 8 个包界，逐个试解码（前 6 包同步命中）定分界（损坏段首字节 0x47
 * 是 ASCII 不膨胀，同步在分界包位也成立，靠试解码区分真分界）；
 * 损坏区内逐字节扫下一个干净段起点（20 包同步，尾段不足 20 包时
 * 以 EOF 对齐收尾判定）。
 * 损坏区整区校验：解码计数 + 188 网格同步对齐率 ≥99% 才修复；
 * 不过则微调起点/终点 ±8 字节重试取对齐率最高者；仍不过整区跳过
 * （记区域图、继续下一干净段，不再整单放弃），跳过总量超
 * skipLimit（调用方给 1% 文件大小）才放弃。
 * 第二遍按区域表输出：干净区 1MB 分块复制，损坏区整区流式解码
 * 写出（截到 188 整数倍）。全程批量 API，无逐包前瞻分配、无逐字节
 * 写；本地 Node 同算法原型 709MB 混合文件修复 4.6 秒、合成形态
 * （头/中/尾损坏、连续损坏段、高密度有损 U+FFFD、段间垃圾、
 * 短干净尾段、全损坏、随机交错）逐字还原。
 * 返回 [cleanPackets, corruptPackets, invalidBytes, unrepairedOffset,
 * skippedBytes, skipCount]，unrepairedOffset=-1 为可重封装。
 */
export function repairTextRoundTripFileImpl(srcPath: string, dstPath: string,
  skipLimit: number): RepairFileResult {
  // 区域表（平行数组）：type 0=干净 1=修复 2=跳过
  const regTypes: number[] = [];
  const regStarts: number[] = [];
  const regEnds: number[] = [];
  const regEmitLens: number[] = [];
  const pushRegion = (type: number, start: number, end: number): void => {
    if (end <= start) {
      return;
    }
    const last: number = regTypes.length - 1;
    if (last >= 0 && regTypes[last] === type && regEnds[last] === start) {
      regEnds[last] = end;
    } else {
      regTypes.push(type);
      regStarts.push(start);
      regEnds.push(end);
      regEmitLens.push(0);
    }
  };
  let cleanPackets: number = 0;
  let corruptPackets: number = 0;
  let invalidBytes: number = 0;
  let skippedBytes: number = 0;
  let skipCount: number = 0;
  let firstSkipOffset: number = -1;
  const skipOffsets: number[] = [];
  const noteSkip = (offset: number, bytes: number): void => {
    if (bytes <= 0) {
      return;
    }
    skippedBytes += bytes;
    skipCount++;
    if (firstSkipOffset < 0) {
      firstSkipOffset = offset;
    }
    if (skipOffsets.length < 50) {
      skipOffsets.push(offset);
    }
  };
  let repairErr: string = '';
  let unrepairedOffset: number = -1;
  const reader: TsRegionReader = new TsRegionReader(srcPath);
  try {
    // 第一遍：扫描映射区域
    while (true) {
      reader.ensure(188 * 24);
      if (reader.avail() === 0) {
        break;
      }
      const run: number = cleanRunAt(reader, 0, 20);
      const cleanEntry: boolean = run >= 20 ||
        (reader.eof && run >= 2 && reader.avail() === run * 188);
      if (cleanEntry) {
        const regionStart: number = reader.absPos();
        let regionEnd: number = -1;
        while (regionEnd < 0) {
          reader.ensure(8 * 1024 * 1024);
          const avail: number = reader.avail();
          const buf: Uint8Array = reader.buf;
          const s: number = reader.start;
          let ok: number = 0;
          while ((ok + 1) * 188 <= avail && buf[s + ok * 188] === 0x47) {
            ok++;
          }
          const breakPos: number = ok * 188;
          const hasBreak: boolean = breakPos < avail && buf[s + breakPos] !== 0x47;
          if (!hasBreak) {
            if (reader.eof) {
              regionEnd = reader.absPos() + ok * 188;
              reader.advance(ok * 188);
            } else {
              // 无断裂：推进到只留 16 包边距（分界回溯用），继续扫
              const safe: number = Math.max(0, ok - 16);
              reader.advance(Math.max(1, safe) * 188);
            }
            continue;
          }
          // 同步断裂：回溯至多 8 个包界试解码定真分界
          reader.ensure(breakPos + 8192);
          let bestB: number = -1;
          let bestScore: number = 0;
          let bestOut: number = 0;
          for (let b: number = Math.max(0, ok - 8); b <= ok; b++) {
            const info: number[] = decodeTrialInfo(reader, b * 188);
            if (info[0] > bestScore) {
              bestScore = info[0];
              bestOut = info[1];
              bestB = b;
            }
          }
          // 短损坏尾段（干净区后仅 1~3 个损坏包）试解码凑不满 4 次同步命中：
          // 按实际解码出的完整包数定阈值，全部完整包同步命中即认分界，
          // 不再把以 0x47 开头的膨胀包按干净包复制导致错位
          const decodedPackets: number = Math.floor(bestOut / 188);
          const requiredScore: number = Math.min(4, decodedPackets);
          if (bestB >= 0 && requiredScore > 0 && bestScore >= requiredScore) {
            regionEnd = reader.absPos() + bestB * 188;
            reader.advance(bestB * 188);
          } else {
            regionEnd = reader.absPos() + ok * 188;
            reader.advance(ok * 188);
          }
        }
        pushRegion(0, regionStart, regionEnd);
      } else {
        const regionStart: number = reader.absPos();
        let cleanStart: number = -1;
        while (cleanStart < 0) {
          reader.ensure(8 * 1024 * 1024);
          const avail: number = reader.avail();
          const buf: Uint8Array = reader.buf;
          const s: number = reader.start;
          const scanLimit: number = reader.eof ? avail :
            Math.max(0, avail - 188 * 20 - 188);
          let i: number = 0;
          while (i < scanLimit) {
            if (buf[s + i] === 0x47) {
              const cr: number = cleanRunAt(reader, i, 20);
              if (cr >= 20 || (reader.eof && cr >= 2 && i + cr * 188 === avail)) {
                cleanStart = i;
                break;
              }
            }
            i++;
          }
          if (cleanStart >= 0) {
            break;
          }
          if (reader.eof || scanLimit === 0) {
            cleanStart = avail;
            break;
          }
          reader.advance(scanLimit);
        }
        const regionEnd: number = reader.absPos() + cleanStart;
        reader.advance(cleanStart);
        pushRegion(1, regionStart, regionEnd);
      }
    }
  } catch (e) {
    repairErr = (e as Error).message;
    unrepairedOffset = reader.absPos();
  } finally {
    reader.close();
  }

  if (repairErr.length === 0) {
    // 损坏区整区校验 / 微调 / 跳过判定
    let srcFile: fs.File | null = null;
    try {
      srcFile = fs.openSync(srcPath, fs.OpenMode.READ_ONLY);
      for (let idx: number = 0; idx < regTypes.length; idx++) {
        if (regTypes[idx] !== 1) {
          continue;
        }
        const start: number = regStarts[idx];
        const end: number = regEnds[idx];
        let v: number[] = validateCorruptRegion(srcFile.fd, start, end);
        let rate: number = v[2] > 0 ? v[1] / v[2] : 0;
        let adjStart: number = start;
        let adjEnd: number = end;
        if (!(rate >= 0.99 && v[0] >= 188)) {
          // 微调候选先用有限窗口筛选边界（整区最多 17 次全量解码太贵），
          // 只对窗口评分最优的候选做整区校验；小区域窗口即整区，结果不变
          let bestWindowRate: number = rate;
          let bestS: number = start;
          let bestE: number = end;
          for (let d: number = 1; d <= 8 && start + d < end; d++) {
            const vv: number[] = validateCorruptRegionWindow(srcFile.fd, start + d, end);
            const rr: number = vv[2] > 0 ? vv[1] / vv[2] : 0;
            if (rr > bestWindowRate) {
              bestWindowRate = rr;
              bestS = start + d;
              bestE = end;
            }
          }
          for (let d: number = 1; d <= 8 && end - d > start; d++) {
            const vv: number[] = validateCorruptRegionWindow(srcFile.fd, start, end - d);
            const rr: number = vv[2] > 0 ? vv[1] / vv[2] : 0;
            if (rr > bestWindowRate) {
              bestWindowRate = rr;
              bestS = start;
              bestE = end - d;
            }
          }
          if ((bestS !== start || bestE !== end) && bestWindowRate >= 0.99) {
            const fullV: number[] = validateCorruptRegion(srcFile.fd, bestS, bestE);
            const fullRate: number = fullV[2] > 0 ? fullV[1] / fullV[2] : 0;
            if (fullRate >= 0.99 && fullV[0] >= 188) {
              v = fullV;
              rate = fullRate;
              adjStart = bestS;
              adjEnd = bestE;
            }
          }
        }
        if (rate >= 0.99 && v[0] >= 188) {
          noteSkip(start, adjStart - start);
          noteSkip(adjEnd, end - adjEnd);
          regStarts[idx] = adjStart;
          regEnds[idx] = adjEnd;
          regEmitLens[idx] = Math.floor(v[0] / 188) * 188;
          // 解码截断丢弃的尾部（不足一包）计入跳过统计，不绕过 skipLimit
          noteSkip(adjEnd, v[0] - regEmitLens[idx]);
          invalidBytes += v[3];
        } else {
          regTypes[idx] = 2;
          noteSkip(start, end - start);
        }
      }
    } catch (e) {
      repairErr = (e as Error).message;
      unrepairedOffset = 0;
    } finally {
      if (srcFile !== null) {
        try {
          fs.closeSync(srcFile);
        } catch (e) {
          // 忽略
        }
      }
    }
  }

  // 区域图统计
  let cleanRegions: number = 0;
  let corruptRegions: number = 0;
  let skipRegions: number = 0;
  let cleanRegionBytes: number = 0;
  let corruptRegionBytes: number = 0;
  for (let i: number = 0; i < regTypes.length; i++) {
    if (regTypes[i] === 0) {
      cleanRegions++;
      cleanRegionBytes += regEnds[i] - regStarts[i];
      cleanPackets += Math.floor((regEnds[i] - regStarts[i]) / 188);
    } else if (regTypes[i] === 1) {
      corruptRegions++;
      corruptRegionBytes += regEmitLens[i];
      corruptPackets += Math.floor(regEmitLens[i] / 188);
    } else {
      skipRegions++;
    }
  }
  const regionLog: string = `逆变换区域图: 干净区 ${cleanRegions} 处共 ${cleanRegionBytes} B、` +
    `修复区 ${corruptRegions} 处共 ${corruptRegionBytes} B、` +
    `跳过 ${skipRegions} 处共 ${skippedBytes} B` +
    (skipOffsets.length > 0 ? `（跳过偏移 ${skipOffsets.slice(0, 20).join(',')}` +
      `${skipCount > 20 ? '…' : ''}）` : '');

  if (repairErr.length > 0) {
    return { stats: [cleanPackets, corruptPackets, invalidBytes,
      unrepairedOffset >= 0 ? unrepairedOffset : 0, skippedBytes, skipCount],
      regionLog: regionLog, err: repairErr };
  }
  if (skippedBytes > skipLimit) {
    return { stats: [cleanPackets, corruptPackets, invalidBytes,
      firstSkipOffset >= 0 ? firstSkipOffset : 0, skippedBytes, skipCount],
      regionLog: regionLog, err: '' };
  }

  // 第二遍：按区域表输出
  try {
    emitRepairedFile(srcPath, dstPath, regTypes, regStarts, regEnds, regEmitLens);
  } catch (e) {
    repairErr = (e as Error).message;
    return { stats: [cleanPackets, corruptPackets, invalidBytes, 0,
      skippedBytes, skipCount], regionLog: regionLog, err: repairErr };
  }
  return { stats: [cleanPackets, corruptPackets, invalidBytes, -1,
    skippedBytes, skipCount], regionLog: regionLog, err: '' };
}

/** 从偏移 base 处数连续 188 对齐同步包（至多 maxRun 个前瞻）。 */
function cleanRunAt(reader: TsRegionReader, base: number, maxRun: number): number {
  let run: number = 0;
  const avail: number = reader.avail();
  while (run < maxRun) {
    const at: number = base + run * 188;
    if (at >= avail || reader.byteAt(at) !== 0x47) {
      break;
    }
    run++;
  }
  return run;
}

/** 试解码评分：从原始偏移 base 解码前 6 包，数 188 对齐同步命中。 */
function decodeTrialScore(reader: TsRegionReader, base: number): number {
  return decodeTrialInfo(reader, base)[0];
}

/** 试解码信息：[同步命中数, 解码字节数]（短尾段按完整包数定阈值用） */
function decodeTrialInfo(reader: TsRegionReader, base: number): number[] {
  const avail: number = reader.avail() - base;
  if (avail <= 0) {
    return [0, 0];
  }
  const take: number = Math.min(avail, 188 * 6 * 2);
  const slice: Uint8Array = reader.buf.slice(reader.start + base,
    reader.start + base + take);
  const text: string = new util.TextDecoder().decodeToString(slice);
  let hits: number = 0;
  let out: number = 0;
  for (let i: number = 0; i < text.length && out < 188 * 6; i++) {
    let cp: number = text.charCodeAt(i);
    if (cp >= 0xD800 && cp <= 0xDBFF && i + 1 < text.length) {
      i++;
      cp = 0x10000;
    }
    let b: number = cp1252ByteForCodePoint(cp);
    if (b < 0) {
      b = 0;
    }
    if (out % 188 === 0 && b === 0x47) {
      hits++;
    }
    out++;
  }
  return [hits, out];
}

/** 整区校验：流式解码计数，返回 [解码字节数, 同步命中, 包数, 无效字节]。
 * 同步命中只在完整包解码完成后累计，末尾残包不计，同步率不超 100%。 */
function validateCorruptRegion(fd: number, start: number, end: number): number[] {
  return validateCorruptRegionRange(fd, start, end, end);
}

/** 有限窗口校验（微调边界筛选）：只解码前 188*1024 字节定候选优劣 */
function validateCorruptRegionWindow(fd: number, start: number, end: number): number[] {
  return validateCorruptRegionRange(fd, start, end, Math.min(end, start + 188 * 1024));
}

function validateCorruptRegionRange(fd: number, start: number, end: number,
  decodeEnd: number): number[] {
  const decoder: util.TextDecoder = new util.TextDecoder();
  let pos: number = start;
  let out: number = 0;
  let hits: number = 0;
  let invalid: number = 0;
  let packetSync: boolean = false;
  while (pos < decodeEnd) {
    const want: number = Math.min(1024 * 1024, decodeEnd - pos);
    const chunk: ArrayBuffer = new ArrayBuffer(want);
    const read: number = fs.readSync(fd, chunk, { offset: pos, length: want });
    if (read <= 0) {
      throw new Error(`TS 修复校验提前 EOF: ${pos}/${end}`);
    }
    pos += read;
    const text: string = decoder.decodeToString(new Uint8Array(chunk, 0, read),
      { stream: pos < decodeEnd });
    for (let i: number = 0; i < text.length; i++) {
      let cp: number = text.charCodeAt(i);
      if (cp >= 0xD800 && cp <= 0xDBFF && i + 1 < text.length) {
        i++;
        cp = 0x10000;
      }
      let b: number = cp1252ByteForCodePoint(cp);
      if (b < 0) {
        b = 0;
        invalid++;
      }
      if (out % 188 === 0) {
        packetSync = b === 0x47;
      }
      out++;
      if (out % 188 === 0 && packetSync) {
        hits++;
      }
    }
  }
  return [out, hits, Math.floor(out / 188), invalid];
}

/** 第二遍输出：干净区整段复制，损坏区整区流式解码写出 emitLen 字节。
 * 先写同目录临时文件，完整写循环 + 输出长度校验后原子替换目标；
 * 提前 EOF/长度不符直接抛错并清理临时文件，不留截断成品。 */
function emitRepairedFile(srcPath: string, dstPath: string, regTypes: number[],
  regStarts: number[], regEnds: number[], regEmitLens: number[]): void {
  if (sameFilePath(srcPath, dstPath)) {
    throw new Error('源文件与目标文件相同，禁止输出。');
  }
  const expected: number = expectedRepairBytes(regTypes, regStarts, regEnds, regEmitLens);
  if (expected < 188) {
    throw new Error('TS 修复输出为空或不足一个完整 TS 包，已放弃');
  }
  const tmpPath: string = makeRepairTempPath(dstPath);
  let written: number = 0;
  try {
    const src: fs.File = fs.openSync(srcPath, fs.OpenMode.READ_ONLY);
    try {
      const dst: fs.File = fs.openSync(tmpPath,
        fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try {
        for (let idx: number = 0; idx < regTypes.length; idx++) {
          if (regTypes[idx] === 0) {
            let pos: number = regStarts[idx];
            while (pos < regEnds[idx]) {
              const want: number = Math.min(1024 * 1024, regEnds[idx] - pos);
              const chunk: ArrayBuffer = new ArrayBuffer(want);
              const read: number = fs.readSync(src.fd, chunk,
                { offset: pos, length: want });
              if (read <= 0) {
                throw new Error(`TS 修复输出提前 EOF（干净区）: ${pos}/${regEnds[idx]}`);
              }
              writeFully(dst.fd, chunk, read);
              written += read;
              pos += read;
            }
          } else if (regTypes[idx] === 1) {
            const decoder: util.TextDecoder = new util.TextDecoder();
            const outBuf: Uint8Array = new Uint8Array(1024 * 1024);
            let pos: number = regStarts[idx];
            let emitted: number = 0;
            while (pos < regEnds[idx] && emitted < regEmitLens[idx]) {
              const want: number = Math.min(1024 * 1024, regEnds[idx] - pos);
              const chunk: ArrayBuffer = new ArrayBuffer(want);
              const read: number = fs.readSync(src.fd, chunk,
                { offset: pos, length: want });
              if (read <= 0) {
                throw new Error(`TS 修复输出提前 EOF（修复区）: ${pos}/${regEnds[idx]}`);
              }
              pos += read;
              const text: string = decoder.decodeToString(
                new Uint8Array(chunk, 0, read), { stream: pos < regEnds[idx] });
              let n: number = 0;
              for (let i: number = 0; i < text.length &&
                emitted + n < regEmitLens[idx]; i++) {
                let cp: number = text.charCodeAt(i);
                if (cp >= 0xD800 && cp <= 0xDBFF && i + 1 < text.length) {
                  i++;
                  cp = 0x10000;
                }
                let b: number = cp1252ByteForCodePoint(cp);
                if (b < 0) {
                  b = 0;
                }
                outBuf[n] = b;
                n++;
                if (n >= outBuf.length) {
                  writeFully(dst.fd, outBuf.buffer as ArrayBuffer, n);
                  emitted += n;
                  written += n;
                  n = 0;
                }
              }
              if (n > 0) {
                writeFully(dst.fd, outBuf.buffer as ArrayBuffer, n);
                emitted += n;
                written += n;
              }
            }
            if (emitted < regEmitLens[idx]) {
              throw new Error(`TS 修复输出提前 EOF（修复区）: ${emitted}/${regEmitLens[idx]}`);
            }
          }
        }
      } finally {
        try {
          fs.closeSync(dst);
        } catch (e) {
          // 忽略
        }
      }
    } finally {
      try {
        fs.closeSync(src);
      } catch (e) {
        // 忽略
      }
    }
    if (written !== expected) {
      throw new Error(`TS 修复输出长度不符: 已写 ${written}，预期 ${expected}`);
    }
    commitRepairTempFile(tmpPath, dstPath, expected);
  } catch (e) {
    try {
      fs.unlinkSync(tmpPath);
    } catch (err) {
      // 临时文件可能尚未创建或已提交
    }
    throw e as Error;
  }
}

/** r572：区域扫描的流式读端（8MB 缓冲压实，内存有界；字段公开供
 * 扫描循环直接访问 buf，避免逐包方法调用）。 */
class TsRegionReader {
  file: fs.File;
  buf: Uint8Array = new Uint8Array(8 * 1024 * 1024);
  start: number = 0;
  end: number = 0;
  consumed: number = 0;
  eof: boolean = false;

  constructor(path: string) {
    this.file = fs.openSync(path, fs.OpenMode.READ_ONLY);
  }

  avail(): number {
    return this.end - this.start;
  }

  absPos(): number {
    return this.consumed;
  }

  byteAt(i: number): number {
    return this.buf[this.start + i];
  }

  advance(n: number): void {
    this.start += n;
    this.consumed += n;
  }

  ensure(n: number): void {
    while (this.avail() < n && !this.eof) {
      if (this.start > 0) {
        this.buf.copyWithin(0, this.start, this.end);
        this.end -= this.start;
        this.start = 0;
      }
      const free: number = this.buf.length - this.end;
      if (free === 0) {
        break;
      }
      const want: number = Math.min(4 * 1024 * 1024, free);
      const chunk: ArrayBuffer = new ArrayBuffer(want);
      const read: number = fs.readSync(this.file.fd, chunk, { length: want });
      if (read <= 0) {
        this.eof = true;
        break;
      }
      this.buf.set(new Uint8Array(chunk, 0, read), this.end);
      this.end += read;
    }
  }

  close(): void {
    try {
      fs.closeSync(this.file);
    } catch (e) {
      // 忽略
    }
  }
}
