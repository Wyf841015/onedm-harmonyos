/**
 * 文件缩略图服务（r751 恢复，第7批分片C）。
 *
 * 视频抽帧（AVImageGenerator，1s 处关键帧、失败回退 0s）与图片
 * 解码缩放（ImageSource），长边 168px。两级缓存：内存 LRU
 * （120 张）+ 磁盘 JPEG（filesDir/thumbs，key 哈希命名、临时文件
 * 写完改名提交，超 2000 张/100MB 按 mtime 清到 1600 张/80MB）。
 * 并发闸门：生成最多 2 路（其中视频最多 1 路，抽帧重），磁盘读
 * 最多 6 路；同 key 请求合并到同一个 Promise，生成失败 60s 内
 * 直接回退图标不重试。prewarm 给列表预热（最多 24 条）后延时
 * 打印命中统计。
 */
import fs from '@ohos.file.fs';
import image from '@ohos.multimedia.image';
import media from '@ohos.multimedia.media';
import { logInfo } from '../utils/Logger';

/** 缩略图类型（与 FileKind 的 video/photo 取值一致）。 */
export enum ThumbKind {
  VIDEO = 'video',
  PHOTO = 'photo'
}

/** prewarm 的一条预热项。 */
export class ThumbPrewarmItem {
  path: string = '';
  size: number = 0;
  mtime: number = 0;
  kind: ThumbKind = ThumbKind.VIDEO;
}

/** 队列里的一单：key/path/kind + 完成回调。 */
class ThumbJob {
  key: string = '';
  path: string = '';
  kind: ThumbKind = ThumbKind.VIDEO;
  /** r890：预热单只读磁盘缓存，未命中不生成（生成留给列表可见时按需） */
  prewarmOnly: boolean = false;
  resolve: (pixel: image.PixelMap | null) => void = () => {};
}

/** 磁盘缓存清理时的一条文件记录。 */
class ThumbDiskEntry {
  path: string = '';
  size: number = 0;
  mtime: number = 0;
}

/** 可生成缩略图的视频扩展名（与 MediaHelper.isVideoFile 口径一致）。 */
const VIDEO_EXTS: string[] = ['.mp4', '.mkv', '.webm', '.ts', '.m2ts', '.mov',
  '.avi', '.flv', '.rmvb', '.vob', '.3gp', '.m4v', '.mpg', '.mpeg', '.wmv', '.asf'];
/** 可生成缩略图的图片扩展名（与 MediaHelper.isImageFile 口径一致，另含 heic/avif）。 */
const PHOTO_EXTS: string[] = ['.jpg', '.jpeg', '.png', '.webp', '.gif', '.bmp',
  '.heic', '.heif', '.avif'];
const FAIL_TTL_MS: number = 60000;
/** 源文件不存在的负缓存时长：文件被删/未落盘时别反复尝试刷日志。 */
const MISSING_TTL_MS: number = 600000;
const MAX_CACHE: number = 120;
const THUMB_PX: number = 168;

export class ThumbnailService {
  private static cache: Map<string, image.PixelMap> = new Map<string, image.PixelMap>();
  private static failedAt: Map<string, number> = new Map<string, number>();
  private static missingAt: Map<string, number> = new Map<string, number>();
  private static pending: Map<string, Promise<image.PixelMap | null>> =
    new Map<string, Promise<image.PixelMap | null>>();
  private static queue: ThumbJob[] = [];
  private static diskQueue: ThumbJob[] = [];
  private static diskRunning: number = 0;
  private static diskHit: number = 0;
  private static diskMiss: number = 0;
  private static writeOk: number = 0;
  private static writeFail: number = 0;
  private static running: number = 0;
  private static runningVideo: number = 0;
  private static thumbDir: string = '';
  private static cleaned: boolean = false;

  /**
   * 初始化磁盘缓存目录（filesDir/thumbs），幂等；首次就绪后
   * 延时 15s 做一次容量清理。目录建不出来只记日志，退化为
   * 纯内存缓存。
   */
  static init(filesDir: string): void {
    if (ThumbnailService.thumbDir.length > 0 || filesDir.length === 0) {
      return;
    }
    try {
      const dir: string = `${filesDir}/thumbs`;
      if (!fs.accessSync(dir)) {
        fs.mkdirSync(dir, true);
      }
      if (!fs.statSync(dir).isDirectory()) {
        throw new Error('thumbs 非目录');
      }
      ThumbnailService.thumbDir = dir;
      // 启动路径不做目录扫描计数（listFileSync 同步扫全目录），清理在延时任务里做
      logInfo('[r751] 缩略图磁盘缓存目录就绪');
      if (!ThumbnailService.cleaned) {
        ThumbnailService.cleaned = true;
        setTimeout(() => {
          ThumbnailService.cleanup();
        }, 60000);
      }
    } catch (e) {
      logInfo(`[r751] 缩略图磁盘缓存目录初始化失败 err=${(e as Error).message}`);
    }
  }

  /** key 的双哈希文件名（FNV-1a + 31 进制多项式，防碰撞）。 */
  static hashKey(key: string): string {
    let h1: number = 2166136261;
    let h2: number = 424242;
    for (let i: number = 0; i < key.length; i++) {
      const c: number = key.charCodeAt(i);
      h1 = Math.imul(h1 ^ c, 0x1000193);
      h2 = Math.imul(h2 ^ c, 31) + i;
    }
    return `${(h1 >>> 0).toString(16)}_${(h2 >>> 0).toString(16)}`;
  }

  /** key 对应的磁盘缓存路径；目录未就绪返回空串。 */
  static diskPath(key: string): string {
    if (ThumbnailService.thumbDir.length === 0) {
      return '';
    }
    return `${ThumbnailService.thumbDir}/${ThumbnailService.hashKey(key)}.jpg`;
  }

  /** 读磁盘缓存并解码；无缓存/空文件/解码失败返回 null（空文件顺手删）。 */
  static async readDisk(key: string): Promise<image.PixelMap | null> {
    const path: string = ThumbnailService.diskPath(key);
    if (path.length === 0) {
      return null;
    }
    let file: fs.File | null = null;
    let source: image.ImageSource | null = null;
    try {
      if (fs.statSync(path).size <= 0) {
        fs.unlinkSync(path);
        return null;
      }
      file = fs.openSync(path, fs.OpenMode.READ_ONLY);
      source = image.createImageSource(file.fd);
      const pixel: image.PixelMap = await source.createPixelMap({
        desiredPixelFormat: image.PixelMapFormat.RGBA_8888
      });
      return pixel;
    } catch (e) {
      return null;
    } finally {
      if (source !== null) {
        try {
          await source.release();
        } catch (e) {
          // 释放失败忽略
        }
      }
      if (file !== null) {
        try {
          fs.closeSync(file);
        } catch (e) {
          // 已关闭则忽略
        }
      }
    }
  }

  /**
   * 缩略图落盘：JPEG q80 写临时文件、校验非空后改名提交，
   * 再校验成品非空。失败只记计数/日志，不影响内存缓存使用。
   */
  static async writeDisk(key: string, pixel: image.PixelMap): Promise<void> {
    const path: string = ThumbnailService.diskPath(key);
    if (path.length === 0) {
      ThumbnailService.writeFail++;
      logInfo('[r751] 缩略图落盘失败 thumbDir 未就绪');
      return;
    }
    const tmpPath: string =
      `${path}.${Date.now()}_${Math.floor(Math.random() * 1000000)}.tmp`;
    let file: fs.File | null = null;
    let packer: image.ImagePacker | null = null;
    try {
      packer = image.createImagePacker();
      file = fs.openSync(tmpPath,
        fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      await packer.packToFile(pixel, file.fd, { format: 'image/jpeg', quality: 80 });
      fs.closeSync(file);
      file = null;
      if (fs.statSync(tmpPath).size <= 0) {
        throw new Error('落盘输出为空');
      }
      fs.renameSync(tmpPath, path);
      const bytes: number = fs.statSync(path).size;
      if (bytes <= 0) {
        throw new Error('落盘校验为空');
      }
      ThumbnailService.writeOk++;
      if (ThumbnailService.writeOk <= 3 || ThumbnailService.writeOk % 24 === 0) {
        logInfo(`[r751] 缩略图落盘 ok=${ThumbnailService.writeOk} ` +
          `fail=${ThumbnailService.writeFail} bytes=${bytes}`);
      }
    } catch (e) {
      ThumbnailService.writeFail++;
      logInfo(`[r751] 缩略图落盘失败 fail=${ThumbnailService.writeFail} ` +
        `err=${(e as Error).message}`);
      try {
        fs.unlinkSync(tmpPath);
      } catch (err) {
        // 临时文件不存在则忽略
      }
    } finally {
      if (file !== null) {
        try {
          fs.closeSync(file);
        } catch (e) {
          // 已关闭则忽略
        }
      }
      if (packer !== null) {
        try {
          await packer.release();
        } catch (e) {
          // 释放失败忽略
        }
      }
    }
  }

  /**
   * 磁盘缓存容量清理：先删 1 小时以上的 .tmp 残留；.jpg 超
   * 2000 张或 100MB 时按 mtime 从旧到新删到 1600 张/80MB 内。
   */
  static cleanup(): void {
    try {
      const names: string[] = fs.listFileSync(ThumbnailService.thumbDir);
      const entries: ThumbDiskEntry[] = [];
      let total: number = 0;
      for (const name of names) {
        const path: string = `${ThumbnailService.thumbDir}/${name}`;
        let stat: fs.Stat;
        try {
          stat = fs.statSync(path);
        } catch (e) {
          continue;
        }
        if (name.endsWith('.tmp')) {
          if (Date.now() - stat.mtime > 3600000) {
            try {
              fs.unlinkSync(path);
            } catch (e) {
              // 删不掉则留待下次
            }
          }
          continue;
        }
        if (!name.endsWith('.jpg')) {
          continue;
        }
        const entry: ThumbDiskEntry = new ThumbDiskEntry();
        entry.path = path;
        entry.size = stat.size;
        entry.mtime = stat.mtime;
        entries.push(entry);
        total += stat.size;
      }
      if (entries.length <= 2000 && total <= 100 * 1024 * 1024) {
        return;
      }
      entries.sort((a: ThumbDiskEntry, b: ThumbDiskEntry) => a.mtime - b.mtime);
      let count: number = entries.length;
      for (const entry of entries) {
        if (count <= 1600 && total <= 80 * 1024 * 1024) {
          break;
        }
        try {
          fs.unlinkSync(entry.path);
          total -= entry.size;
          count--;
        } catch (e) {
          // 删不掉则跳过
        }
      }
      logInfo(`[r749] 缩略图磁盘缓存清理后 total=${total}`);
    } catch (e) {
      // 目录不可读则本轮不清理
    }
  }

  /** 缓存 key：路径|大小|mtime|版本（文件变了 key 就变）。 */
  static keyOf(path: string, size: number, mtime: number): string {
    return `${path}|${size}|${mtime}|v2`;
  }

  /** 查内存缓存（命中刷新 LRU 顺序）；未命中返回 null。 */
  static peek(key: string): image.PixelMap | null {
    const pixel: image.PixelMap | undefined = ThumbnailService.cache.get(key);
    if (pixel === undefined) {
      return null;
    }
    ThumbnailService.cache.delete(key);
    ThumbnailService.cache.set(key, pixel);
    return pixel;
  }

  /**
   * 请求缩略图：内存命中直接回；近期失败过直接回 null；同 key
   * 在途请求合并；否则先查磁盘、未命中再排队生成。
   */
  /** 源文件现在是否真实存在且非空（下载落位后为 true）。 */
  private static sourceReady(path: string): boolean {
    try {
      const stat: fs.Stat = fs.statSync(path);
      return stat.isFile() && stat.size > 0;
    } catch (e) {
      return false;
    }
  }

  /**
   * 下载完成/归位后清掉该路径的负缓存：下载中任务卡提前请求过
   * 缩略图（文件未落位）会把路径毒进 missingAt/failedAt，不清的话
   * 完成後最长 10 分钟都回退图标。key 形状 path|size|mtime|v2。
   */
  static invalidate(path: string): void {
    ThumbnailService.missingAt.delete(path);
    const prefix: string = `${path}|`;
    const stale: string[] = [];
    ThumbnailService.failedAt.forEach((_at: number, key: string) => {
      if (key.startsWith(prefix)) {
        stale.push(key);
      }
    });
    for (const key of stale) {
      ThumbnailService.failedAt.delete(key);
    }
  }

  /**
   * 路径是否值得尝试生成缩略图：已知视频/图片扩展名才尝试；
   * 无扩展名按调用方 kind 尝试（无后缀媒体流成品）；其余
   * （hap/zip/apk/pdf 等非媒体）直接回退图标，不生成、不刷
   * 失败日志、不进负缓存重试。
   */
  static isThumbablePath(path: string): boolean {
    const parts: string[] = path.split('/');
    const name: string = parts[parts.length - 1].toLowerCase();
    const dot: number = name.lastIndexOf('.');
    if (dot <= 0) {
      return true;
    }
    const ext: string = name.substring(dot);
    return VIDEO_EXTS.includes(ext) || PHOTO_EXTS.includes(ext);
  }

  static request(key: string, path: string,
    kind: ThumbKind): Promise<image.PixelMap | null> {
    if (!ThumbnailService.isThumbablePath(path)) {
      return Promise.resolve(null);
    }
    const cached: image.PixelMap | null = ThumbnailService.peek(key);
    if (cached !== null) {
      return Promise.resolve(cached);
    }
    // 负缓存只挡「文件仍不存在」：新下载落位后文件已出现，立即
    // 清掉 missing/failed 记录正常生成，不被 10 分钟负缓存误伤
    const missingAt: number | undefined = ThumbnailService.missingAt.get(path);
    if (missingAt !== undefined && Date.now() - missingAt < MISSING_TTL_MS) {
      if (!ThumbnailService.sourceReady(path)) {
        return Promise.resolve(null);
      }
      ThumbnailService.invalidate(path);
    }
    const failedAt: number | undefined = ThumbnailService.failedAt.get(key);
    if (failedAt !== undefined && Date.now() - failedAt < FAIL_TTL_MS) {
      return Promise.resolve(null);
    }
    const pending: Promise<image.PixelMap | null> | undefined =
      ThumbnailService.pending.get(key);
    if (pending !== undefined) {
      return pending;
    }
    const promise: Promise<image.PixelMap | null> =
      new Promise<image.PixelMap | null>(
        (resolve: (pixel: image.PixelMap | null) => void) => {
          const job: ThumbJob = new ThumbJob();
          job.key = key;
          job.path = path;
          job.kind = kind;
          job.resolve = resolve;
          ThumbnailService.diskQueue.push(job);
          ThumbnailService.pumpDisk();
        });
    ThumbnailService.pending.set(key, promise);
    return promise;
  }

  /** 磁盘读泵：最多 6 路并发；命中入内存缓存，未命中转生成队列。 */
  private static pumpDisk(): void {
    while (ThumbnailService.diskRunning < 6 && ThumbnailService.diskQueue.length > 0) {
      const job: ThumbJob = ThumbnailService.diskQueue.shift() as ThumbJob;
      ThumbnailService.diskRunning++;
      ThumbnailService.readDisk(job.key).then((pixel: image.PixelMap | null) => {
        ThumbnailService.diskRunning--;
        if (pixel !== null) {
          ThumbnailService.diskHit++;
          ThumbnailService.putCache(job.key, pixel);
          ThumbnailService.pending.delete(job.key);
          job.resolve(pixel);
        } else if (job.prewarmOnly) {
          // r890：预热未命中直接收口。此前转生成队列，每次冷启动都对
          // 抽帧必失败的大 MKV 重抽一遍（负缓存只在内存、进程死即忘），
          // 是活动任务=0 仍发烫的主力；可见行按需生成不受影响
          ThumbnailService.diskMiss++;
          ThumbnailService.pending.delete(job.key);
          job.resolve(null);
        } else {
          ThumbnailService.diskMiss++;
          ThumbnailService.queue.push(job);
          ThumbnailService.pump();
        }
        ThumbnailService.pumpDisk();
      });
    }
  }

  /**
   * 列表预热：最多排 24 条未缓存/未在途的，先走磁盘队列；
   * 3s 后打印命中/落盘统计。
   */
  static prewarm(items: ThumbPrewarmItem[]): void {
    const t0: number = Date.now();
    let n: number = 0;
    for (const it of items) {
      if (n >= 24) {
        break;
      }
      if (!ThumbnailService.isThumbablePath(it.path)) {
        continue;
      }
      const key: string = ThumbnailService.keyOf(it.path, it.size, it.mtime);
      const missAt: number | undefined = ThumbnailService.missingAt.get(it.path);
      if (missAt !== undefined && Date.now() - missAt < MISSING_TTL_MS &&
        ThumbnailService.sourceReady(it.path)) {
        ThumbnailService.invalidate(it.path);
      }
      const failAt: number | undefined = ThumbnailService.failedAt.get(key);
      if (ThumbnailService.peek(key) !== null || ThumbnailService.pending.has(key) ||
        (missAt !== undefined && Date.now() - missAt < MISSING_TTL_MS &&
          !ThumbnailService.sourceReady(it.path)) ||
        (failAt !== undefined && Date.now() - failAt < FAIL_TTL_MS)) {
        continue;
      }
      n++;
      const promise: Promise<image.PixelMap | null> =
        new Promise<image.PixelMap | null>(
          (resolve: (pixel: image.PixelMap | null) => void) => {
            const job: ThumbJob = new ThumbJob();
            job.key = key;
            job.path = it.path;
            job.kind = it.kind;
            job.prewarmOnly = true;
            job.resolve = resolve;
            ThumbnailService.diskQueue.push(job);
          });
      ThumbnailService.pending.set(key, promise);
    }
    ThumbnailService.pumpDisk();
    setTimeout(() => {
      logInfo(`[r751] 缩略图预热 n=${n} diskHit=${ThumbnailService.diskHit} ` +
        `diskMiss=${ThumbnailService.diskMiss} writeOk=${ThumbnailService.writeOk} ` +
        `writeFail=${ThumbnailService.writeFail} cost=${Date.now() - t0}ms`);
    }, 3000);
  }

  /** 生成泵：最多 2 路、视频最多 1 路；视频被闸住时照片可插队。 */
  private static pump(): void {
    while (ThumbnailService.running < 2 && ThumbnailService.queue.length > 0) {
      let index: number = -1;
      for (let i: number = 0; i < ThumbnailService.queue.length; i++) {
        const job: ThumbJob = ThumbnailService.queue[i];
        if (job.kind === ThumbKind.VIDEO && ThumbnailService.runningVideo >= 1) {
          continue;
        }
        index = i;
        break;
      }
      if (index < 0) {
        return;
      }
      const job: ThumbJob = ThumbnailService.queue.splice(index, 1)[0];
      ThumbnailService.running++;
      if (job.kind === ThumbKind.VIDEO) {
        ThumbnailService.runningVideo++;
      }
      ThumbnailService.generate(job).then((pixel: image.PixelMap | null) => {
        ThumbnailService.running--;
        if (job.kind === ThumbKind.VIDEO) {
          ThumbnailService.runningVideo--;
        }
        ThumbnailService.pending.delete(job.key);
        if (pixel !== null) {
          ThumbnailService.putCache(job.key, pixel);
          ThumbnailService.failedAt.delete(job.key);
        } else if (!ThumbnailService.missingAt.has(job.path) &&
          ThumbnailService.isThumbablePath(job.path)) {
          // 文件未落位（missing）/非媒体不算生成失败，不进 failedAt，
          // 落位后下一次请求即可生成
          ThumbnailService.failedAt.set(job.key, Date.now());
        }
        job.resolve(pixel);
        ThumbnailService.pump();
      });
    }
  }

  /** 入内存缓存并按 LRU 淘汰到上限。 */
  private static putCache(key: string, pixel: image.PixelMap): void {
    ThumbnailService.cache.set(key, pixel);
    while (ThumbnailService.cache.size > MAX_CACHE) {
      const oldest: string | undefined = ThumbnailService.cache.keys().next().value;
      if (oldest === undefined) {
        break;
      }
      ThumbnailService.cache.delete(oldest);
    }
  }

  /** 生成一单：8s 超时兜底回 null；成功顺手落盘。 */
  private static async generate(job: ThumbJob): Promise<image.PixelMap | null> {
    if (!ThumbnailService.isThumbablePath(job.path)) {
      return null;
    }
    // 生成前先 stat：源文件不存在（已删/未落盘/登记残留）直接跳过并
    // 负缓存，不进抽帧/解码、不刷失败日志；pending 由 pump 统一清理。
    try {
      const srcStat: fs.Stat = fs.statSync(job.path);
      if (!srcStat.isFile() || srcStat.size <= 0) {
        ThumbnailService.missingAt.set(job.path, Date.now());
        return null;
      }
      ThumbnailService.missingAt.delete(job.path);
    } catch (e) {
      ThumbnailService.missingAt.set(job.path, Date.now());
      return null;
    }
    try {
      const work: Promise<image.PixelMap | null> = job.kind === ThumbKind.VIDEO ?
        ThumbnailService.videoThumb(job.path) : ThumbnailService.photoThumb(job.path);
      const timeout: Promise<image.PixelMap | null> =
        new Promise<image.PixelMap | null>(
          (resolve: (pixel: image.PixelMap | null) => void) => {
            setTimeout(() => {
              resolve(null);
            }, 8000);
          });
      const pixel: image.PixelMap | null = await Promise.race([work, timeout]);
      if (pixel !== null) {
        await ThumbnailService.writeDisk(job.key, pixel);
      }
      return pixel;
    } catch (e) {
      const errMsg: string = (e as Error).message;
      logInfo(`[r746] 缩略图生成失败回退图标 path=${job.path} ` +
        `err=${errMsg && errMsg.length > 0 ? errMsg : `${e}`}`);
      return null;
    }
  }

  /** 长边缩到 THUMB_PX 的目标尺寸（保持宽高比）；尺寸未知回正方形。 */
  private static fitSize(width: number, height: number): image.Size {
    if (width <= 0 || height <= 0) {
      return { width: THUMB_PX, height: THUMB_PX };
    }
    if (height >= width) {
      return { width: Math.round(THUMB_PX * width / height), height: THUMB_PX };
    }
    return { width: THUMB_PX, height: Math.round(THUMB_PX * height / width) };
  }

  /**
   * 视频抽帧：先读元数据定目标尺寸（90/270 度旋转交换宽高），
   * 抽 1s 处最近关键帧，失败回退抽 0s。空文件回 null。
   */
  private static async videoThumb(path: string): Promise<image.PixelMap | null> {
    const file: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY);
    let generator: media.AVImageGenerator | null = null;
    try {
      const size: number = fs.statSync(path).size;
      if (size <= 0) {
        return null;
      }
      generator = await media.createAVImageGenerator();
      generator.fdSrc = { fd: file.fd, offset: 0, length: size };
      let dstSize: image.Size = { width: THUMB_PX, height: THUMB_PX };
      let extractor: media.AVMetadataExtractor | null = null;
      try {
        extractor = await media.createAVMetadataExtractor();
        extractor.fdSrc = { fd: file.fd, offset: 0, length: size };
        const meta: media.AVMetadata = await extractor.fetchMetadata();
        const width: number = Number(meta.videoWidth ?? '0');
        const height: number = Number(meta.videoHeight ?? '0');
        const orientation: number = Number(meta.videoOrientation ?? '0');
        dstSize = (orientation === 90 || orientation === 270) ?
          ThumbnailService.fitSize(height, width) :
          ThumbnailService.fitSize(width, height);
      } catch (e) {
        // 元数据读不到就用正方形目标尺寸抽帧
      } finally {
        if (extractor !== null) {
          try {
            await extractor.release();
          } catch (e) {
            // 释放失败忽略
          }
        }
      }
      try {
        return await generator.fetchScaledFrameByTime(1000000,
          media.AVImageQueryOptions.AV_IMAGE_QUERY_CLOSEST_SYNC, dstSize);
      } catch (e) {
        return await generator.fetchScaledFrameByTime(0,
          media.AVImageQueryOptions.AV_IMAGE_QUERY_CLOSEST_SYNC, dstSize);
      }
    } finally {
      if (generator !== null) {
        try {
          await generator.release();
        } catch (e) {
          // 释放失败忽略
        }
      }
      try {
        fs.closeSync(file);
      } catch (e) {
        // 已关闭则忽略
      }
    }
  }

  /** 图片缩略图：解码时直接按目标尺寸出图。 */
  private static async photoThumb(path: string): Promise<image.PixelMap | null> {
    const file: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY);
    let source: image.ImageSource | null = null;
    try {
      source = image.createImageSource(file.fd);
      const info: image.ImageInfo = await source.getImageInfo();
      const pixel: image.PixelMap = await source.createPixelMap({
        desiredSize: ThumbnailService.fitSize(info.size.width, info.size.height),
        desiredPixelFormat: image.PixelMapFormat.RGBA_8888
      });
      return pixel;
    } finally {
      if (source !== null) {
        try {
          await source.release();
        } catch (e) {
          // 释放失败忽略
        }
      }
      try {
        fs.closeSync(file);
      } catch (e) {
        // 已关闭则忽略
      }
    }
  }
}
