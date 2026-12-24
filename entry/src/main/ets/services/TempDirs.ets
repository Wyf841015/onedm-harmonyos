/**
 * r631：下载临时文件目录组织与自动清理。
 *
 * 此前 HLS/DASH 分片临时文件与成品同目录（成品在公共下载目录时临时文件
 * 也落公共目录，污染文件管理器、易被误认成品），直连单次下载在
 * cacheDir 平铺。统一收进沙箱 filesDir/download-temp/<类型>/<taskId>/：
 * - 类型：video（HLS/DASH/视频直链）/ image / audio / file（其余）；
 * - taskId 隔离：并发任务互不干扰，清理只删本任务子目录；
 * - 成品仍写目标下载目录/媒体库，临时文件不对外暴露；
 * - 历史版本残留在目标目录的 .hls_*_<taskId>* / .dash_<taskId>* /
 *   .aria2 伴随文件，清理时兼容匹配一并清除（绝不碰成品 filePath）。
 *
 * 清理时机由 DownloadEngine 把关：成功且后处理（合并/转码/入库）完成、
 * 彻底失败（自动重试耗尽/不重试）、用户取消/删除时调 cleanupTaskTemp；
 * 暂停待续传、自动重试退避/分片重试中保留（续传靠暂存片/写盘真相）。
 * 所有删除逐个 try/catch，单文件失败不阻断其余清理与状态回调。
 */
import fs from '@ohos.file.fs';
import statfs from '@ohos.file.statvfs';
import { DownloadTaskInfo } from '../models/DownloadTask';
import { logInfo, logWarn } from '../utils/Logger';
import { yieldToFrame } from '../utils/YieldFrame';

/** 临时根目录名（filesDir 下，沙箱持久区——cacheDir 可能被系统清，续传暂存不能放那） */
const TEMP_ROOT_NAME: string = 'download-temp';

const VIDEO_EXTS: string[] = ['mp4', 'm4v', 'mkv', 'webm', 'mov', 'avi', 'flv', 'ts', 'm3u8', 'mpd'];
const IMAGE_EXTS: string[] = ['jpg', 'jpeg', 'png', 'gif', 'webp', 'bmp', 'avif', 'heic', 'heif'];
const AUDIO_EXTS: string[] = ['mp3', 'm4a', 'aac', 'ogg', 'opus', 'flac', 'wav'];

/** 历史版本临时文件名前缀（目标目录残留兼容清理用，均后接 <taskId>） */
const LEGACY_PREFIXES: string[] = [
  '.hls_spool_', '.hls_sniff_', '.hls_seg_', '.hls_utls_seg_', '.hls_aria2_seg_',
  '.hls_init_', '.hls_aria2_init_', '.hls_key_', '.hls_aria2_key_',
  '.hls_playlist_', '.hls_utls_playlist_', '.hls_aria2_playlist_',
  '.hls_audio_', '.hls_merged_', '.hls_write_truth_', '.hls_takeover_recipe_', '.dash_'
];

export class TempDirs {
  /** 临时根目录绝对路径（DownloadEngine.init 注入 filesDir 后确立；空=未注入） */
  private static rootDir: string = '';
  /** cacheDir（历史 single_<taskId>.tmp 残留清理用） */
  private static cacheDir: string = '';
  /** r942：legacyDir（多为公共 Download 目录，文件成千上万）列举缓存：
   * 启动清扫逐任务 cleanupTaskTemp 原先每任务全目录 listFileSync 一遍，
   * 同目录 15 秒内只列一次；删掉的名字同步从缓存剔除防重复 unlink。
   * 历史平铺残留不会新产生，TTL 内漏看新文件无影响。 */
  private static legacyListDir: string = '';
  private static legacyListAt: number = 0;
  private static legacyListNames: string[] = [];

  private static legacyNames(dir: string): string[] {
    const now: number = Date.now();
    if (TempDirs.legacyListDir === dir && now - TempDirs.legacyListAt < 15000) {
      return TempDirs.legacyListNames;
    }
    const names: string[] = fs.listFileSync(dir);
    TempDirs.legacyListDir = dir;
    TempDirs.legacyListAt = now;
    TempDirs.legacyListNames = names;
    return names;
  }

  /** 引擎初始化时注入沙箱目录（与 BrowserGateHosts.init 同点位） */
  static init(filesDir: string, cacheDir: string): void {
    TempDirs.rootDir = `${filesDir}/${TEMP_ROOT_NAME}`;
    TempDirs.cacheDir = cacheDir;
    try {
      fs.mkdirSync(TempDirs.rootDir, true);
    } catch (e) {
      // 已存在/建不出来都不阻塞：taskTempDir 每次再试，失败回落旧目录
    }
  }

  /** 媒体类型子目录名 */
  static kindOf(task: DownloadTaskInfo): string {
    if (task.isM3u8 || task.isMpd) {
      return 'video';
    }
    const name: string = task.fileName.toLowerCase();
    const dot: number = name.lastIndexOf('.');
    const ext: string = dot >= 0 ? name.substring(dot + 1) : '';
    if (VIDEO_EXTS.includes(ext)) {
      return 'video';
    }
    if (IMAGE_EXTS.includes(ext)) {
      return 'image';
    }
    if (AUDIO_EXTS.includes(ext)) {
      return 'audio';
    }
    return 'file';
  }

  /**
   * 本任务临时子目录 <root>/<kind>/<taskId>（确保存在）。
   * 未注入根目录（引擎 init 前的异常路径）或建目录失败时回落成品目录下
   * .onedm-temp/<kind>/<taskId>，仍保持类型+taskId 隔离，不回平铺。
   */
  static taskTempDir(task: DownloadTaskInfo): string {
    const kind: string = TempDirs.kindOf(task);
    let base: string = TempDirs.rootDir;
    if (base.length === 0) {
      const outDir: string = task.filePath.substring(0, task.filePath.lastIndexOf('/'));
      base = `${outDir}/.onedm-temp`;
    }
    const dir: string = `${base}/${kind}/${task.id}`;
    try {
      fs.mkdirSync(dir, true);
    } catch (e) {
      // 已存在是常态；真建不出来时后续写文件会以原错误口径失败
    }
    return dir;
  }

  /** 历史平铺位置（成品目录），续传兼容读/残留清理用 */
  static legacyDirOf(task: DownloadTaskInfo): string {
    return task.filePath.substring(0, task.filePath.lastIndexOf('/'));
  }

  /**
   * 清理一个任务的全部临时文件：新子目录整棵删 + 历史目标目录残留
   * （.hls_*_<taskId>*、.dash_<taskId>*、含 .aria2 伴随）+ 历史
   * cacheDir/single_<taskId>.tmp。逐个 try/catch，绝不删成品 filePath，
   * 绝不碰其它任务（taskId 全串匹配）。返回清掉的文件数。
   */
  static cleanupTaskTemp(task: DownloadTaskInfo, reason: string, excludeKind: string = ''): number {
    let removed: number = 0;
    // ① 新子目录（四种类型都扫：任务改名/类型判定变化时旧类型目录也不留）
    if (TempDirs.rootDir.length > 0) {
      for (const kind of ['video', 'image', 'audio', 'file']) {
        if (kind === excludeKind) {
          continue;
        }
        removed += TempDirs.removeTree(`${TempDirs.rootDir}/${kind}/${task.id}`, task.filePath);
      }
    }
    // ② 回落子目录（未注入期建的 .onedm-temp）
    const legacyDir: string = TempDirs.legacyDirOf(task);
    if (legacyDir.length > 0) {
      for (const kind of ['video', 'image', 'audio', 'file']) {
        if (kind === excludeKind) {
          continue;
        }
        removed += TempDirs.removeTree(`${legacyDir}/.onedm-temp/${kind}/${task.id}`, task.filePath);
      }
      // ③ 历史平铺残留：前缀+taskId 精确匹配（含 .tmp.aria2 伴随）
      // r942：目录列举走 15 秒缓存（legacyNames），同目录批量清扫只列一次
      try {
        const names: string[] = TempDirs.legacyNames(legacyDir);
        for (let i: number = names.length - 1; i >= 0; i--) {
          const name: string = names[i];
          if (!TempDirs.isLegacyTempName(name, task.id)) {
            continue;
          }
          const path: string = `${legacyDir}/${name}`;
          if (path === task.filePath) {
            continue;
          }
          try {
            fs.unlinkSync(path);
            names.splice(i, 1);
            removed++;
          } catch (e) {
            // 单文件删不掉（句柄占用等）不阻断其余清理
          }
        }
      } catch (e) {
        // 目录读不到（授权过期等）跳过历史残留，不阻断
      }
    }
    // ④ 历史直连临时文件 cacheDir/single_<taskId>.tmp(+.aria2)
    if (TempDirs.cacheDir.length > 0) {
      for (const suffix of ['.tmp', '.tmp.aria2']) {
        try {
          fs.unlinkSync(`${TempDirs.cacheDir}/single_${task.id}${suffix}`);
          removed++;
        } catch (e) {
          // 不存在是常态
        }
      }
    }
    if (removed > 0) {
      logInfo(`临时文件清理（${reason}）: ${task.fileName} 清掉 ${removed} 个`);
    }
    return removed;
  }

  /**
   * r640：按 taskId 清临时（任务对象已不在内存/DB 只剩孤儿目录时用）：
   * 四种类型子目录整棵删 + 历史 cacheDir/single_<taskId>.tmp(+.aria2)。
   */
  static cleanupTaskTempById(taskId: string, reason: string): number {
    let removed: number = 0;
    if (taskId.length === 0) {
      return 0;
    }
    if (TempDirs.rootDir.length > 0) {
      for (const kind of ['video', 'image', 'audio', 'file']) {
        removed += TempDirs.removeTree(`${TempDirs.rootDir}/${kind}/${taskId}`, '');
      }
    }
    if (TempDirs.cacheDir.length > 0) {
      for (const suffix of ['.tmp', '.tmp.aria2']) {
        try {
          fs.unlinkSync(`${TempDirs.cacheDir}/single_${taskId}${suffix}`);
          removed++;
        } catch (e) {
          // 不存在是常态
        }
      }
    }
    if (removed > 0) {
      logInfo(`临时文件清理（${reason}）: taskId=${taskId} 清掉 ${removed} 个`);
    }
    return removed;
  }

  /**
   * r640：冷启动僵尸目录清扫——扫 download-temp/<kind>/ 下全部子目录，
   * 名字不在已知任务 id 集合里的视为强杀/删除遗留，整棵递归删除。
   * knownIds 由引擎在执行时刻现取（任务表+在跑集合），新任务不会误伤；
   * 逐项 try/catch，单目录失败不阻断其余。返回清掉的文件数。
   */
  static async sweepOrphanTempDirs(knownIds: Set<string>): Promise<number> {
    const startedAt: number = Date.now();
    // r942 诊断：清扫开始/结束都打日志（旧口径无孤儿时全程静默，
    // APP_FREEZE 时无法判断卡没卡在清扫里）
    logInfo(`[r942] 僵尸临时目录清扫开始 known=${knownIds.size}`);
    let removed: number = 0;
    let orphanDirs: number = 0;
    if (TempDirs.rootDir.length === 0) {
      logInfo('[r942] 僵尸临时目录清扫结束：rootDir 未注入，跳过');
      return 0;
    }
    // 先收集孤儿目录清单，再逐个分片删除（每目录/每 6ms 让出一帧，
    // 强杀遗留成千分片文件时不再一口气同步删完堵主线程）
    const orphans: string[] = [];
    for (const kind of ['video', 'image', 'audio', 'file']) {
      const kindDir: string = `${TempDirs.rootDir}/${kind}`;
      let names: string[] = [];
      try {
        names = fs.listFileSync(kindDir);
      } catch (e) {
        continue; // 类型目录不存在是常态
      }
      for (const name of names) {
        if (name.length === 0 || name === '.' || name === '..' || knownIds.has(name)) {
          continue;
        }
        const path: string = `${kindDir}/${name}`;
        try {
          if (!fs.statSync(path).isDirectory()) {
            continue; // 只清子目录，散文件不动（非本机制产物）
          }
        } catch (e) {
          continue;
        }
        orphans.push(path);
      }
    }
    for (const path of orphans) {
      orphanDirs++;
      removed += await TempDirs.removeTreeChunked(path, '');
      await yieldToFrame();
    }
    logInfo(`[r942] 僵尸临时目录清扫结束：删 ${orphanDirs} 个无主目录，` +
      `清掉 ${removed} 个文件，elapsedMs=${Date.now() - startedAt}`);
    return removed;
  }

  /** r942：removeTree 的分片版（清扫专用）——递归删除，每约 6ms
   * 让出一帧；语义与同步版一致（逐项 try/catch、protectPath 永不删） */
  private static async removeTreeChunked(dir: string, protectPath: string): Promise<number> {
    let removed: number = 0;
    let names: string[] = [];
    try {
      names = fs.listFileSync(dir);
    } catch (e) {
      return 0; // 目录不存在是常态
    }
    let sliceStart: number = Date.now();
    for (const name of names) {
      const path: string = `${dir}/${name}`;
      if (path === protectPath) {
        continue;
      }
      try {
        const st: fs.Stat = fs.statSync(path);
        if (st.isDirectory()) {
          removed += await TempDirs.removeTreeChunked(path, protectPath);
        } else {
          fs.unlinkSync(path);
          removed++;
        }
      } catch (e) {
        logWarn(`临时文件删除失败（不阻断其余清理）: ${name}`);
      }
      if (Date.now() - sliceStart >= 6) {
        await yieldToFrame();
        sliceStart = Date.now();
      }
    }
    try {
      fs.rmdirSync(dir);
    } catch (e) {
      // 非空（有文件删不掉）或已不存在，下次清理再试
    }
    return removed;
  }

  /**
   * 临时产物落位到成品路径：先 rename（同卷零拷贝），跨卷/公共目录
   * FUSE 拒绝时回落 copy+删源。失败抛错由调用方按原口径处理。
   */
  static moveTo(src: string, dst: string): void {
    try {
      fs.renameSync(src, dst);
      return;
    } catch (e) {
      // 跨文件系统 rename 不行，走拷贝
    }
    // r636：跨卷拷贝落盘前防爆盘（rename 成功不占新空间，不查）：
    // 可用须 > 源大小*1.2，不足抛明确文案，源文件保留不强写。
    let srcSize: number = 0;
    try {
      srcSize = fs.statSync(src).size;
    } catch (e) {
      srcSize = 0;
    }
    if (srcSize > 0) {
      const slash: number = dst.lastIndexOf('/');
      const probePath: string = slash > 0 ? dst.substring(0, slash) : dst;
      let freeBytes: number = -1;
      try {
        freeBytes = statfs.getFreeSizeSync(probePath);
      } catch (e) {
        logWarn(`防爆盘(临时产物落位)：statvfs 失败，降级放行: ${(e as Error).message}`);
      }
      const need: number = Math.floor(srcSize * 1.2);
      if (freeBytes >= 0 && freeBytes <= need) {
        const cleanMb: number = Math.ceil((need - freeBytes) / (1024 * 1024));
        throw new Error(`存储空间不足（需清理约 ${cleanMb} MB）：文件落位需约 ` +
          `${Math.ceil(need / (1024 * 1024))} MB（含 20% 安全余量），` +
          `当前可用 ${Math.floor(freeBytes / (1024 * 1024))} MB`);
      }
    }
    fs.copyFileSync(src, dst);
    try {
      fs.unlinkSync(src);
    } catch (e) {
      // 源删不掉由任务清理兜底
    }
  }

  /** 历史临时文件名判定：已知前缀 + taskId +（_序号/扩展名/.aria2 伴随） */
  private static isLegacyTempName(name: string, taskId: string): boolean {
    for (const prefix of LEGACY_PREFIXES) {
      const head: string = `${prefix}${taskId}`;
      if (name === head || name.startsWith(`${head}_`) || name.startsWith(`${head}.`)) {
        return true;
      }
    }
    return false;
  }

  /** 递归删目录树（逐项 try/catch；protectPath 永不删） */
  private static removeTree(dir: string, protectPath: string): number {
    let removed: number = 0;
    let names: string[] = [];
    try {
      names = fs.listFileSync(dir);
    } catch (e) {
      return 0; // 目录不存在是常态
    }
    for (const name of names) {
      const path: string = `${dir}/${name}`;
      if (path === protectPath) {
        continue;
      }
      try {
        const st: fs.Stat = fs.statSync(path);
        if (st.isDirectory()) {
          removed += TempDirs.removeTree(path, protectPath);
        } else {
          fs.unlinkSync(path);
          removed++;
        }
      } catch (e) {
        logWarn(`临时文件删除失败（不阻断其余清理）: ${name}`);
      }
    }
    try {
      fs.rmdirSync(dir);
    } catch (e) {
      // 非空（有文件删不掉）或已不存在，下次清理再试
    }
    return removed;
  }
  /** 确保临时目录存在且确为目录（建不出来/被文件占位返回 false） */
  private static ensureTempDir(dir: string): boolean {
    try {
      fs.mkdirSync(dir, true);
    } catch (e) {
      // 已存在是常态，下面 stat 再确认
    }
    try {
      return fs.statSync(dir).isDirectory();
    } catch (e) {
      return false;
    }
  }

  /**
   * 探针临时文件路径 <root>/probe/<kind>_<毫秒>_<随机>.tmp；
   * 未注入根目录或 probe 目录建不出来返回空串（调用方据此放弃探针）。
   */
  static probeTempPath(kind: string): string {
    if (TempDirs.rootDir.length === 0) {
      return '';
    }
    const dir: string = `${TempDirs.rootDir}/probe`;
    if (!TempDirs.ensureTempDir(dir)) {
      return '';
    }
    const name: string = `${kind}_${Date.now()}_${Math.floor(Math.random() * 1000000)}.tmp`;
    return `${dir}/${name}`;
  }
}
