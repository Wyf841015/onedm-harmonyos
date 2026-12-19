/**
 * 下载完成后的文件后处理（r491 新增，原创实现；r751 严格校验版恢复）
 *
 * 两件事，都只作用于“新完成”的任务（由 DownloadEngine 在完成链末尾调用，
 * 历史已完成文件不回溯）：
 * 1. 按类型分类：按扩展名把文件移入下载目录下的分类子文件夹
 *    （视频 / 图片 / 音频 / 文档 / 压缩包 / 其他）。移动只在文件当前所在
 *    目录内做（同目录 rename），失败就留在原地并记日志，绝不丢文件。
 *    uniqueFilePath/uniqueDirPath 绝不返回已占用路径：序号候选耗尽时用
 *    时间戳+进程内序号兜底，访问检查异常一律视为已占用（不覆盖保证）。
 * 2. 自动解压 ZIP：用 @ohos.zlib 解压到同名文件夹。解压前手动解析 ZIP
 *    中央目录做严格校验（@ohos.zlib 没有列条目接口）：EOCD 必须合法且
 *    注释长度吻合；ZIP64 走定位记录→ZIP64 EOCD 完整解析，不再尾部
 *    签名扫描兜底；中央目录逐条校验签名/截断/条目数/总解压量/压缩比/
 *    加密/压缩方式/符号链接/重复路径/路径层级/多磁盘，任一不合规整包
 *    拒绝（原包保留、任务不标失败）。校验通过后把解压预算（总解压量+
 *    源文件大小/mtime）登记在 zipBudgetByPath，unzipZipTo 必须凭未过期
 *    且源文件未变化的预算才解压；解压中轮询输出目录大小，超预算即截断
 *    输出并在结束后清理，实际输出超预算同样清理并报错——@ohos.zlib
 *    没有输出限额接口，这是实际输出限额的兜底实现。
 *
 * 注意 @ohos.zlib 文档口径要求 inFile/outFile 为应用沙箱路径；下载文件在
 * 公共下载目录时能否解压以真机为准，失败走上面的保留口径，不阻塞完成流程。
 */
import fs from '@ohos.file.fs';
import zlib from '@ohos.zlib';
import util from '@ohos.util';
import statfs from '@ohos.file.statvfs';
import { logInfo, logWarn } from '../utils/Logger';

/** 分类文件夹名 */
export const FILE_CATEGORIES: string[] = ['视频', '图片', '音频', '文档', '压缩包', '其他'];

const VIDEO_EXTS: string[] = ['mp4', 'mkv', 'mov', 'avi', 'webm', 'flv', 'ts', 'm2ts',
  'm4v', 'wmv', 'rmvb', 'rm', '3gp', 'mpg', 'mpeg', 'mts'];
const IMAGE_EXTS: string[] = ['jpg', 'jpeg', 'png', 'gif', 'webp', 'bmp', 'svg', 'ico',
  'avif', 'heic', 'heif', 'tif', 'tiff'];
const AUDIO_EXTS: string[] = ['mp3', 'm4a', 'aac', 'flac', 'wav', 'ogg', 'opus', 'wma',
  'ape', 'mid', 'midi', 'weba', 'amr', 'm4b', 'oga', 'aiff', 'aif', 'caf', 'ac3', 'dts', 'mka'];
const DOC_EXTS: string[] = ['pdf', 'doc', 'docx', 'xls', 'xlsx', 'ppt', 'pptx', 'txt',
  'md', 'epub', 'mobi', 'azw3', 'csv', 'json', 'xml', 'html', 'htm', 'rtf', 'odt'];
const ARCHIVE_EXTS: string[] = ['zip', 'rar', '7z', 'tar', 'gz', 'bz2', 'xz', 'tgz'];

/** 文件名小写扩展名（无点）；无扩展名返回 '' */
export function extOfFile(fileName: string): string {
  const dot: number = fileName.lastIndexOf('.');
  if (dot <= 0 || dot === fileName.length - 1) {
    return '';
  }
  return fileName.substring(dot + 1).toLowerCase();
}

/** 按扩展名取分类文件夹名（恒返回六类之一） */
export function categoryOfFile(fileName: string): string {
  const ext: string = extOfFile(fileName);
  if (VIDEO_EXTS.includes(ext)) {
    return '视频';
  }
  if (IMAGE_EXTS.includes(ext)) {
    return '图片';
  }
  if (AUDIO_EXTS.includes(ext)) {
    return '音频';
  }
  if (DOC_EXTS.includes(ext)) {
    return '文档';
  }
  if (ARCHIVE_EXTS.includes(ext)) {
    return '压缩包';
  }
  return '其他';
}

/** 父目录（根目录下返回 '/'，无 '/' 返回 ''） */
export function parentDirOf(path: string): string {
  const slash: number = path.lastIndexOf('/');
  if (slash === 0) {
    return '/';
  }
  return slash > 0 ? path.substring(0, slash) : '';
}

/** 路径是否被占用：访问检查抛异常也视为占用，绝不把不确定路径当空位 */
function pathOccupied(path: string): boolean {
  try {
    return fs.accessSync(path);
  } catch (e) {
    return true;
  }
}

/** 递归建目录并确认落位的是目录（已存在且为目录也算成功） */
export function ensureDir(dir: string): boolean {
  try {
    try {
      fs.mkdirSync(dir, true);
    } catch (e) {
      // 已存在等情况交给下面的 stat 确认
    }
    return fs.statSync(dir).isDirectory();
  } catch (e) {
    return false;
  }
}

/** unique* 序号候选耗尽时的兜底唯一后缀序号（进程内递增） */
let uniqueSeq: number = 0;

/** 目标文件已存在时在扩展名前加 (1)、(2)… 序号，绝不覆盖 */
export function uniqueFilePath(dir: string, fileName: string): string {
  const first: string = `${dir}/${fileName}`;
  if (!pathOccupied(first)) {
    return first;
  }
  const dot: number = fileName.lastIndexOf('.');
  const base: string = dot > 0 ? fileName.substring(0, dot) : fileName;
  const ext: string = dot > 0 ? fileName.substring(dot) : '';
  for (let n: number = 1; n < 1000; n++) {
    const candidate: string = `${dir}/${base} (${n})${ext}`;
    if (!pathOccupied(candidate)) {
      return candidate;
    }
  }
  uniqueSeq++;
  return `${dir}/${base} (${Date.now()}-${uniqueSeq})${ext}`;
}

/** 目标文件夹已存在时加 (1)、(2)… 序号，绝不复用已占用目录 */
export function uniqueDirPath(dir: string, folderName: string): string {
  const first: string = `${dir}/${folderName}`;
  if (!pathOccupied(first)) {
    return first;
  }
  for (let n: number = 1; n < 1000; n++) {
    const candidate: string = `${dir}/${folderName} (${n})`;
    if (!pathOccupied(candidate)) {
      return candidate;
    }
  }
  uniqueSeq++;
  return `${dir}/${folderName} (${Date.now()}-${uniqueSeq})`;
}

// ---------------- ZIP 条目安全校验 ----------------

const EOCD_SIG: number = 0x06054b50;
const CENTRAL_SIG: number = 0x02014b50;
const ZIP64_LOCATOR_SIG: number = 0x07064b50;
const ZIP64_EOCD_SIG: number = 0x06064b50;
/** EOCD 最多在文件尾 64KB 注释 + 22 字节本体范围内 */
const EOCD_SEARCH_MAX: number = 65557 + 22;
/** 中央目录大小上限（32MB）：超过拒绝，避免按声明大小分配内存爆掉 */
const MAX_CD_SIZE: number = 32 * 1024 * 1024;
/** 条目数上限 */
const MAX_ZIP_ENTRIES: number = 100000;
/** 解压后总大小上限（32GB） */
const MAX_UNCOMPRESSED_TOTAL: number = 32 * 1024 * 1024 * 1024;
/** 单条目名长度上限 */
const MAX_ENTRY_NAME_LENGTH: number = 4096;

function u16le(buf: Uint8Array, off: number): number {
  return buf[off] | (buf[off + 1] << 8);
}

function u32le(buf: Uint8Array, off: number): number {
  return ((buf[off] | (buf[off + 1] << 8) | (buf[off + 2] << 16) |
    (buf[off + 3] << 24)) >>> 0);
}

/** 64 位小端整数；超出安全整数范围返回 -1（调用方按非法处理） */
function u64le(buf: Uint8Array, off: number): number {
  const lo: number = u32le(buf, off);
  const hi: number = u32le(buf, off + 4);
  const value: number = hi * 4294967296 + lo;
  return value <= 9007199254740991 ? value : -1;
}

/** 单个条目名是否危险：绝对路径 / 盘符 / 任一路径段为 `..`（'/' 与 '\\' 都当分隔符） */
function isUnsafeEntryName(name: string): boolean {
  if (name.length === 0) {
    return false;
  }
  if (name.startsWith('/') || name.startsWith('\\')) {
    return true;
  }
  if (/^[a-zA-Z]:/.test(name)) {
    return true;
  }
  const segments: string[] = name.split(/[\\/]/);
  for (const seg of segments) {
    if (seg === '..') {
      return true;
    }
  }
  return false;
}

/** 中央目录严格校验结果：reason 非空=拒绝原因；totalUncompressed=声明解压总量 */
class ZipCheckResult {
  reason: string = '';
  totalUncompressed: number = 0;
}

/**
 * 严格遍历中央目录：签名/截断/条目数与声明一致性/extra 字段（含 ZIP64
 * 大小与偏移、多磁盘）/加密/压缩方式/符号链接/条目名安全与层级/重复
 * 路径/大小矛盾/总解压量/压缩比全部校验。任一不合规返回带 reason 的结果。
 * expectedEntries 为 EOCD 声明条目数，zipSize 为源文件大小（压缩比口径）。
 */
function scanCentralDirStrict(buf: Uint8Array, expectedEntries: number,
  zipSize: number): ZipCheckResult {
  const result: ZipCheckResult = new ZipCheckResult();
  const decoder: util.TextDecoder = new util.TextDecoder('utf-8');
  const seen: Set<string> = new Set<string>();
  let off: number = 0;
  let count: number = 0;
  let totalUncompressed: number = 0;
  let totalCompressed: number = 0;
  while (off < buf.length) {
    if (buf.length - off < 46) {
      result.reason = 'ZIP 中央目录截断（条目头不完整）';
      return result;
    }
    if (u32le(buf, off) !== CENTRAL_SIG) {
      result.reason = 'ZIP 中央目录签名异常，无法完整校验';
      return result;
    }
    const flags: number = u16le(buf, off + 8);
    const method: number = u16le(buf, off + 10);
    let compressedSize: number = u32le(buf, off + 20);
    let uncompressedSize: number = u32le(buf, off + 24);
    const nameLen: number = u16le(buf, off + 28);
    const extraLen: number = u16le(buf, off + 30);
    const commentLen: number = u16le(buf, off + 32);
    const diskStart: number = u16le(buf, off + 34);
    const externalAttrs: number = u32le(buf, off + 38);
    let localOffset: number = u32le(buf, off + 42);
    const entryLen: number = 46 + nameLen + extraLen + commentLen;
    if (entryLen > buf.length - off) {
      result.reason = 'ZIP 中央目录条目截断';
      return result;
    }
    if (nameLen > MAX_ENTRY_NAME_LENGTH) {
      result.reason = 'ZIP 条目名过长，拒绝自动解压';
      return result;
    }
    // extra 字段逐个走：ZIP64(0x0001) 按饱和字段顺序补真实大小/偏移，
    // 字段必须完整消费，截断或残留都拒绝
    let extraOff: number = off + 46 + nameLen;
    const extraEnd: number = extraOff + extraLen;
    while (extraOff + 4 <= extraEnd) {
      const extraId: number = u16le(buf, extraOff);
      const extraSize: number = u16le(buf, extraOff + 2);
      const dataOff: number = extraOff + 4;
      const dataEnd: number = dataOff + extraSize;
      if (dataEnd > extraEnd) {
        result.reason = 'ZIP 条目 extra 字段截断';
        return result;
      }
      if (extraId === 1) {
        let p: number = dataOff;
        if (uncompressedSize === 4294967295) {
          if (p + 8 > dataEnd) {
            result.reason = 'ZIP64 条目大小字段缺失';
            return result;
          }
          uncompressedSize = u64le(buf, p);
          p += 8;
        }
        if (compressedSize === 4294967295) {
          if (p + 8 > dataEnd) {
            result.reason = 'ZIP64 条目大小字段缺失';
            return result;
          }
          compressedSize = u64le(buf, p);
          p += 8;
        }
        if (localOffset === 4294967295) {
          if (p + 8 > dataEnd) {
            result.reason = 'ZIP64 条目偏移字段缺失';
            return result;
          }
          localOffset = u64le(buf, p);
          p += 8;
        }
        if (diskStart === 65535) {
          if (p + 4 > dataEnd || u32le(buf, p) !== 0) {
            result.reason = 'ZIP 多磁盘条目不支持自动解压';
            return result;
          }
        }
      }
      extraOff += 4 + extraSize;
    }
    if (extraOff !== extraEnd) {
      result.reason = 'ZIP 条目 extra 字段不完整';
      return result;
    }
    if (uncompressedSize < 0 || compressedSize < 0 || localOffset < 0) {
      result.reason = 'ZIP 条目大小/偏移超出可处理范围';
      return result;
    }
    if (diskStart !== 0 && diskStart !== 65535) {
      result.reason = 'ZIP 多磁盘条目不支持自动解压';
      return result;
    }
    if ((flags & 1) !== 0) {
      result.reason = 'ZIP 含加密条目，不支持自动解压';
      return result;
    }
    if (method !== 0 && method !== 8) {
      result.reason = `ZIP 压缩方式 ${method} 不支持自动解压`;
      return result;
    }
    if (((externalAttrs >> 16) & 61440) === 40960) {
      result.reason = 'ZIP 含符号链接条目，拒绝自动解压';
      return result;
    }
    const name: string = decoder.decodeToString(
      buf.subarray(off + 46, off + 46 + nameLen));
    if (name.indexOf('\0') >= 0 || isUnsafeEntryName(name)) {
      result.reason = `包含不安全条目: ${name}`;
      return result;
    }
    if (name.split(/[\\/]/).length > 64) {
      result.reason = 'ZIP 条目路径层级过深，拒绝自动解压';
      return result;
    }
    if (seen.has(name)) {
      result.reason = `ZIP 含重复条目路径: ${name}`;
      return result;
    }
    seen.add(name);
    if (compressedSize === 0 && uncompressedSize > 0) {
      result.reason = 'ZIP 条目声明大小矛盾（压缩为 0 而解压非 0）';
      return result;
    }
    totalUncompressed += uncompressedSize;
    totalCompressed += compressedSize;
    if (totalUncompressed > MAX_UNCOMPRESSED_TOTAL) {
      result.reason = `ZIP 解压总量超过上限 ${MAX_UNCOMPRESSED_TOTAL} 字节，拒绝自动解压`;
      return result;
    }
    count++;
    if (count > expectedEntries) {
      result.reason = 'ZIP 中央目录条目数超过声明，无法完整校验';
      return result;
    }
    off += entryLen;
  }
  if (off !== buf.length || count !== expectedEntries) {
    result.reason = `ZIP 中央目录不完整（解析 ${count}/${expectedEntries} 条）`;
    return result;
  }
  // 压缩比异常（zip bomb）：总量 >512MB 且对压缩量/源文件任一口径 >500 倍
  if (totalUncompressed > 512 * 1024 * 1024 && totalCompressed > 0 &&
    totalUncompressed / totalCompressed > 500) {
    result.reason = 'ZIP 压缩比异常（疑似 zip bomb），拒绝自动解压';
    return result;
  }
  if (totalUncompressed > 512 * 1024 * 1024 && zipSize > 0 &&
    totalUncompressed / zipSize > 500) {
    result.reason = 'ZIP 压缩比异常（疑似 zip bomb），拒绝自动解压';
    return result;
  }
  result.totalUncompressed = totalUncompressed;
  return result;
}

// ---------------- 解压预算登记 ----------------

/** 校验通过的解压预算：path → "总解压量|源大小|源mtime|登记时刻" */
const zipBudgetByPath: Map<string, string> = new Map<string, string>();
/** 预算有效期（10 分钟）：过期必须重新校验 */
const ZIP_BUDGET_TTL_MS: number = 10 * 60 * 1000;
/** 预算登记表上限，超出淘汰最旧一条 */
const ZIP_BUDGET_MAX: number = 64;

function setZipBudget(zipPath: string, totalUncompressed: number, zipSize: number,
  zipMtime: number): void {
  const now: number = Date.now();
  const expired: string[] = [];
  zipBudgetByPath.forEach((value: string, key: string) => {
    const parts: string[] = value.split('|');
    const ts: number = parts.length > 3 ? parseInt(parts[3], 10) : 0;
    if (!(ts > 0) || now - ts > ZIP_BUDGET_TTL_MS) {
      expired.push(key);
    }
  });
  for (const key of expired) {
    zipBudgetByPath.delete(key);
  }
  zipBudgetByPath.delete(zipPath);
  zipBudgetByPath.set(zipPath, `${totalUncompressed}|${zipSize}|${zipMtime}|${now}`);
  while (zipBudgetByPath.size > ZIP_BUDGET_MAX) {
    let oldest: string = '';
    zipBudgetByPath.forEach((value: string, key: string) => {
      if (oldest.length === 0) {
        oldest = key;
      }
    });
    if (oldest.length === 0) {
      break;
    }
    zipBudgetByPath.delete(oldest);
  }
}

/** 目录大小未知哨兵（读不到/层级过深/溢出）：调用方按超限处理 */
const DIR_SIZE_UNKNOWN: number = 9007199254740991;

/** 递归统计目录总大小；任一层读不到返回 DIR_SIZE_UNKNOWN（不低估） */
function dirTotalSize(dir: string, depth: number): number {
  if (depth > 64) {
    return DIR_SIZE_UNKNOWN;
  }
  let names: string[] = [];
  try {
    names = fs.listFileSync(dir);
  } catch (e) {
    return DIR_SIZE_UNKNOWN;
  }
  let total: number = 0;
  for (const name of names) {
    const child: string = `${dir}/${name}`;
    try {
      const stat: fs.Stat = fs.statSync(child);
      if (stat.isDirectory()) {
        const sub: number = dirTotalSize(child, depth + 1);
        if (sub >= DIR_SIZE_UNKNOWN) {
          return DIR_SIZE_UNKNOWN;
        }
        total += sub;
      } else {
        total += stat.size;
      }
      if (total >= DIR_SIZE_UNKNOWN) {
        return DIR_SIZE_UNKNOWN;
      }
    } catch (e) {
      return DIR_SIZE_UNKNOWN;
    }
  }
  return total;
}

/** 递归删除目录内容（不删 dir 本身）；全部成功返回 true */
function removeDirRecursive(dir: string, depth: number): boolean {
  if (depth > 64) {
    return false;
  }
  let names: string[] = [];
  try {
    names = fs.listFileSync(dir);
  } catch (e) {
    return false;
  }
  let ok: boolean = true;
  for (const name of names) {
    const child: string = `${dir}/${name}`;
    try {
      const stat: fs.Stat = fs.statSync(child);
      if (stat.isDirectory()) {
        if (!removeDirRecursive(child, depth + 1)) {
          ok = false;
        }
        fs.rmdirSync(child);
      } else {
        fs.unlinkSync(child);
      }
    } catch (e) {
      ok = false;
    }
  }
  return ok;
}

/** 递归截断目录内全部文件到 0（解压超限时止损，不删目录结构）；全部成功返回 true */
function truncateDirFiles(dir: string, depth: number): boolean {
  if (depth > 64) {
    return false;
  }
  let names: string[] = [];
  try {
    names = fs.listFileSync(dir);
  } catch (e) {
    return false;
  }
  let ok: boolean = true;
  for (const name of names) {
    const child: string = `${dir}/${name}`;
    try {
      const stat: fs.Stat = fs.statSync(child);
      if (stat.isDirectory()) {
        if (!truncateDirFiles(child, depth + 1)) {
          ok = false;
        }
      } else {
        fs.truncateSync(child, 0);
      }
    } catch (e) {
      ok = false;
    }
  }
  return ok;
}

/**
 * 解压前严格校验 ZIP：安全返回 '' 并登记解压预算，危险/读不出结构返回
 * 原因串（同时作废该路径旧预算）。主路径按 EOCD → 中央目录精确定位；
 * EOCD 字段饱和时按 ZIP64 定位记录 → ZIP64 EOCD 解析，无法完整校验
 * 一律拒绝，不再尾部签名扫描兜底。
 */
export async function findUnsafeZipEntry(zipPath: string): Promise<string> {
  zipBudgetByPath.delete(zipPath);
  let file: fs.File | null = null;
  try {
    const stat: fs.Stat = await fs.stat(zipPath);
    const size: number = stat.size;
    if (size < 22) {
      return '文件太小，不是有效的 ZIP';
    }
    file = await fs.open(zipPath, fs.OpenMode.READ_ONLY);
    // 读文件尾找 EOCD：签名命中且注释长度与文件尾吻合才算合法
    const tailLen: number = Math.min(size, EOCD_SEARCH_MAX);
    const tailBuf: ArrayBuffer = new ArrayBuffer(tailLen);
    const readTail: number = await fs.read(file.fd, tailBuf,
      { offset: size - tailLen, length: tailLen });
    if (readTail !== tailLen) {
      return '读取 ZIP 文件尾不完整，无法校验';
    }
    const tail: Uint8Array = new Uint8Array(tailBuf);
    let eocdAt: number = -1;
    for (let i: number = tail.length - 22; i >= 0; i--) {
      if (u32le(tail, i) === EOCD_SIG &&
        i + 22 + u16le(tail, i + 20) === tail.length) {
        eocdAt = i;
        break;
      }
    }
    if (eocdAt < 0) {
      return '读不到 ZIP 中央目录（无合法 EOCD），无法校验条目安全';
    }
    const eocdAbs: number = size - tailLen + eocdAt;
    let entries: number = u16le(tail, eocdAt + 10);
    let cdSize: number = u32le(tail, eocdAt + 12);
    let cdOffset: number = u32le(tail, eocdAt + 16);
    const saturated: boolean = entries === 65535 || cdSize === 4294967295 ||
      cdOffset === 4294967295;
    let cdEndAbs: number = eocdAbs;
    if (saturated) {
      // ZIP64：EOCD 前 20 字节必须是定位记录，再按其偏移读 ZIP64 EOCD
      if (eocdAbs < 20) {
        return 'ZIP64 定位记录缺失，无法完整校验';
      }
      const locatorBuf: ArrayBuffer = new ArrayBuffer(20);
      const readLocator: number = await fs.read(file.fd, locatorBuf,
        { offset: eocdAbs - 20, length: 20 });
      const locator: Uint8Array = new Uint8Array(locatorBuf);
      if (readLocator !== 20 || u32le(locator, 0) !== ZIP64_LOCATOR_SIG) {
        return 'ZIP64 定位记录缺失，无法完整校验';
      }
      if (u32le(locator, 4) !== 0 || u32le(locator, 16) !== 1) {
        return 'ZIP64 多磁盘不支持自动解压';
      }
      const zip64EocdAt: number = u64le(locator, 8);
      if (zip64EocdAt < 0 || zip64EocdAt + 56 > eocdAbs - 20) {
        return 'ZIP64 中央目录记录位置非法';
      }
      const recordBuf: ArrayBuffer = new ArrayBuffer(56);
      const readRecord: number = await fs.read(file.fd, recordBuf,
        { offset: zip64EocdAt, length: 56 });
      const record: Uint8Array = new Uint8Array(recordBuf);
      if (readRecord !== 56 || u32le(record, 0) !== ZIP64_EOCD_SIG) {
        return 'ZIP64 中央目录记录缺失，无法完整校验';
      }
      const recordSize: number = u64le(record, 4);
      if (recordSize < 44 || zip64EocdAt + 12 + recordSize !== eocdAbs - 20) {
        return 'ZIP64 中央目录记录大小非法';
      }
      if (u32le(record, 16) !== 0 || u32le(record, 20) !== 0) {
        return 'ZIP64 多磁盘不支持自动解压';
      }
      const entriesOnDisk: number = u64le(record, 24);
      entries = u64le(record, 32);
      cdSize = u64le(record, 40);
      cdOffset = u64le(record, 48);
      if (entriesOnDisk < 0 || entries < 0 || cdSize < 0 || cdOffset < 0 ||
        entriesOnDisk !== entries) {
        return 'ZIP64 中央目录字段矛盾，无法完整校验';
      }
      cdEndAbs = zip64EocdAt;
    } else {
      if (u16le(tail, eocdAt + 4) !== 0 || u16le(tail, eocdAt + 6) !== 0 ||
        u16le(tail, eocdAt + 8) !== entries) {
        return 'ZIP 多磁盘不支持自动解压';
      }
    }
    if (entries > MAX_ZIP_ENTRIES) {
      return `ZIP 条目数 ${entries} 超过上限 ${MAX_ZIP_ENTRIES}，拒绝自动解压`;
    }
    if (cdSize > MAX_CD_SIZE) {
      return `ZIP 中央目录过大（${cdSize} 字节），拒绝自动解压`;
    }
    if (entries > 0 && cdSize < entries * 46) {
      return 'ZIP 中央目录大小与条目数矛盾，无法完整校验';
    }
    // 中央目录可能不在 cdOffset 处（自解压前缀等）：按与 EOCD 的相对
    // 位置修正偏移，修正量为负说明结构非法
    const prefix: number = cdEndAbs - cdSize - cdOffset;
    if (prefix < 0) {
      return 'ZIP 中央目录位置非法，无法完整校验';
    }
    const cdAbs: number = cdOffset + prefix;
    if (cdSize === 0) {
      if (entries === 0) {
        setZipBudget(zipPath, 0, size, stat.mtime);
        return '';
      }
      return 'ZIP 中央目录为空但声明有条目，无法完整校验';
    }
    const cdBuf: ArrayBuffer = new ArrayBuffer(cdSize);
    const readCd: number = await fs.read(file.fd, cdBuf,
      { offset: cdAbs, length: cdSize });
    if (readCd !== cdSize) {
      return '读取 ZIP 中央目录不完整，无法校验';
    }
    const check: ZipCheckResult = scanCentralDirStrict(
      new Uint8Array(cdBuf), entries, size);
    if (check.reason.length > 0) {
      return check.reason;
    }
    // 剩余空间预检：解压总量超过可用空间 95% 拒绝；statfs 失败降级放行
    try {
      const parent: string = parentDirOf(zipPath);
      const freeBytes: number = statfs.getFreeSizeSync(
        parent.length > 0 ? parent : zipPath);
      if (freeBytes >= 0 && check.totalUncompressed > freeBytes * 0.95) {
        return `ZIP 解压后约 ${check.totalUncompressed} 字节，超过剩余空间，拒绝自动解压`;
      }
    } catch (e) {
      logWarn(`ZIP 解压剩余空间检查失败，降级放行: ${(e as Error).message}`);
    }
    setZipBudget(zipPath, check.totalUncompressed, size, stat.mtime);
    return '';
  } catch (e) {
    return `读取 ZIP 失败: ${(e as Error).message}`;
  } finally {
    if (file) {
      try {
        await fs.close(file);
      } catch (e) {
        // 忽略
      }
    }
  }
}

/**
 * 解压 ZIP 到 destDir（调用方保证已建目录）。必须先经 findUnsafeZipEntry
 * 校验并登记预算：无预算/预算过期/源文件校验后变化都拒绝解压。解压中
 * 轮询输出大小，超预算（+1MB 容差）截断输出并在结束后清理；失败时
 * 原包不动，已解出的部分清理掉。成功返回 ''，失败返回原因串。
 */
export async function unzipZipTo(zipPath: string, destDir: string): Promise<string> {
  const raw: string = zipBudgetByPath.get(zipPath) ?? '';
  zipBudgetByPath.delete(zipPath);
  if (raw.length === 0) {
    return 'ZIP 未经条目安全校验，拒绝解压';
  }
  const parts: string[] = raw.split('|');
  const totalBudget: number = parseInt(parts[0], 10);
  const budgetTs: number = parts.length > 3 ? parseInt(parts[3], 10) : 0;
  if (!(budgetTs > 0) || Date.now() - budgetTs > ZIP_BUDGET_TTL_MS) {
    return 'ZIP 校验预算已过期，请重新校验后解压';
  }
  try {
    const stat: fs.Stat = await fs.stat(zipPath);
    if (`${stat.size}` !== parts[1] || `${stat.mtime}` !== parts[2]) {
      return 'ZIP 文件在校验后发生变化，拒绝解压';
    }
  } catch (e) {
    return `读取 ZIP 失败: ${(e as Error).message}`;
  }
  // 残余补完（审查表 291）：预算登记后磁盘可能已被其他任务填满，解压前
  // 按预算总量再查一次剩余空间；statfs 失败仍降级放行不误杀
  try {
    const freeBytes: number = statfs.getFreeSizeSync(destDir);
    if (freeBytes >= 0 && totalBudget > freeBytes * 0.95) {
      return `ZIP 解压后约 ${totalBudget} 字节，超过剩余空间，拒绝自动解压`;
    }
  } catch (e) {
    logWarn(`ZIP 解压剩余空间检查失败，降级放行: ${(e as Error).message}`);
  }
  let settled: boolean = false;
  let decompressError: Error | null = null;
  const decompressing: Promise<void> = zlib.decompressFile(zipPath, destDir)
    .then((): void => {
      settled = true;
    })
    .catch((e: Error): void => {
      settled = true;
      decompressError = e;
    });
  let overBudget: boolean = false;
  let truncateWarned: boolean = false;
  try {
    while (!settled) {
      await new Promise<void>((resolve: () => void): void => {
        setTimeout(resolve, 100);
      });
      if (settled) {
        break;
      }
      const current: number = dirTotalSize(destDir, 0);
      if (current > totalBudget + 1024 * 1024) {
        if (!overBudget) {
          overBudget = true;
          const currentText: string = current >= DIR_SIZE_UNKNOWN ?
            `${current}` : `当前 ${current}`;
          logWarn(`自动解压输出已超声明预算 ${totalBudget}（${currentText}），截断输出并待解压结束清理 ${destDir}`);
        }
        if (!truncateDirFiles(destDir, 0) && !truncateWarned) {
          truncateWarned = true;
          logWarn(`自动解压超限截断不完整: ${destDir}`);
        }
      }
    }
    await decompressing;
    if (overBudget) {
      const removed: boolean = removeDirRecursive(destDir, 0);
      return `解压实际大小超过声明总量 ${totalBudget}` +
        `${removed ? '' : `，清理不完整（残留见 ${destDir}`}` + '）';
    }
    if (decompressError) {
      throw decompressError as Error;
    }
    if (totalBudget >= 0) {
      const actual: number = dirTotalSize(destDir, 0);
      if (actual > totalBudget + 1024 * 1024) {
        const actualText: string = `${actual}`;
        logWarn(`自动解压实际输出 ${actualText} 超声明预算 ${totalBudget}，清理 ${destDir}`);
        const removed: boolean = removeDirRecursive(destDir, 0);
        return `解压实际大小 ${actualText} 超过声明总量 ${totalBudget}` +
          `${removed ? '' : `，清理不完整（残留见 ${destDir}`}` + '）';
      }
    }
    logInfo(`自动解压完成: ${zipPath} → ${destDir}`);
    return '';
  } catch (e) {
    const removed: boolean = removeDirRecursive(destDir, 0);
    let msg: string = (e as Error).message ?? `${e}`;
    if (msg.length === 0) {
      msg = '解压失败（未知错误）';
    }
    if (!removed) {
      msg = `${msg}（部分文件清理不完整，残留见 ${destDir}）`;
    }
    logWarn(`自动解压失败（原包保留）: ${zipPath}: ${msg}`);
    return msg;
  }
}
