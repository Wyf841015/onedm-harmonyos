/**
 * 文件列表工具（r254 布局改版新增，UI 支撑代码）。
 * 列出系统“下载”目录里的文件并按类型分类，供文件页与“详细信息”视图共用。
 * 只读目录、不改任何下载逻辑；文件本身的打开/导出/删除走现有 MediaHelper / fs。
 */
import fs from '@ohos.file.fs';
import common from '@ohos.app.ability.common';
import { BusinessError } from '@ohos.base';
import { PublicDownloadDir } from '../services/PublicDownloadDir';
import { MediaHelper } from '../services/MediaHelper';
import { DownloadEngine } from '../services/DownloadEngine';
import { DownloadTaskInfo } from '../models/DownloadTask';
import { FILE_CATEGORIES } from '../services/FilePostProcess';
import { logInfo, logWarn } from './Logger';
import { writeTextFully } from './FsIo';

/** 文件类型 */
export enum FileKind {
  VIDEO = 'video',
  PHOTO = 'photo',
  AUDIO = 'audio',
  OTHER = 'other'
}

/** 一个文件条目 */
export class ListedFile {
  name: string = '';
  /** 完整路径 */
  path: string = '';
  size: number = 0;
  kind: FileKind = FileKind.OTHER;
  /** 扩展名（小写，不含点） */
  ext: string = '';
  /** 修改时间（毫秒时间戳，列出失败时为 0） */
  mtime: number = 0;
  /** r491：所在子文件夹（相对扫描根目录，如「视频」或「a/b」）；就在根目录
   * 下时为空。文件页在大小后以小字标注，让分类后的文件能认出归属 */
  folderLabel: string = '';

  constructor(name: string, path: string, size: number, mtime: number) {
    this.name = name;
    this.path = path;
    this.size = size;
    this.mtime = mtime;
    const dot: number = name.lastIndexOf('.');
    this.ext = dot >= 0 ? name.substring(dot + 1).toLowerCase() : '';
    this.kind = FileLister.kindOf(this.ext);
  }

  /** 类型中文名（文件详情弹窗用） */
  get kindLabel(): string {
    switch (this.kind) {
      case FileKind.VIDEO:
        return '视频';
      case FileKind.PHOTO:
        return '图片';
      case FileKind.AUDIO:
        return '音频';
      default:
        return '文件';
    }
  }

  /** 图片文件才有缩略图（直接用本地文件当 Image 源） */
  get thumbUri(): string {
    return this.kind === FileKind.PHOTO ? `file://${this.path}` : '';
  }
}

// r751：扩展名表扩充（m4v/wmv/rm/3gp/mpg/mts、heif/svg/ico/tif、
// weba/wma/ape/midi/amr/m4b/oga/aiff/caf/ac3/dts/mka 等）
const VIDEO_EXTS: string[] = ['mp4', 'mkv', 'webm', 'mov', 'avi', 'flv', 'ts', 'm2ts', 'm3u8', 'rmvb', 'vob',
  'm4v', 'wmv', 'rm', '3gp', '3g2', 'mpg', 'mpeg', 'mts'];
const PHOTO_EXTS: string[] = ['jpg', 'jpeg', 'png', 'gif', 'webp', 'bmp', 'heic', 'avif',
  'heif', 'svg', 'ico', 'tif', 'tiff'];
const AUDIO_EXTS: string[] = ['mp3', 'm4a', 'aac', 'flac', 'wav', 'ogg', 'opus',
  'weba', 'wma', 'ape', 'mid', 'midi', 'amr', 'm4b', 'oga', 'aiff', 'aif', 'caf', 'ac3', 'dts', 'mka'];

/** r751：文件列表快照文件（filesDir/file-list-cache.json）的一行 */
interface FileSnapshotRow {
  name?: string;
  path?: string;
  size?: number;
  mtime?: number;
  folderLabel?: string;
}

/** r751：文件列表快照文件结构（version 1） */
interface FileSnapshot {
  version?: number;
  savedAt?: number;
  files?: FileSnapshotRow[];
}

/** r751：任务产物记录里本模块需要的一行（等价 DownloadEngine.artifactsOf
 * 的 path 字段；该方法在引擎侧为 private，本模块本地解析
 * artifactPathsJson，不改引擎可见性） */
interface ArtifactPathRow {
  path?: string;
}

/** 按筛选统计数量 */
export interface FileKindCounts {
  all: number;
  video: number;
  photo: number;
  audio: number;
  other: number;
}

export class FileLister {
  /** r751：内存缓存的上次扫描结果（null = 还没扫过/快照未载入） */
  private static cachedFiles: ListedFile[] | null = null;
  /** r751：缓存对应的扫描目录集（dirs 以 '|' 连接） */
  private static cachedKey: string = '';
  /** r751：缓存对应的 filesDirtyTick（-1 = 无效/空结果不缓存，
   * -2 = 磁盘快照载入、尚未与当前脏标记对账） */
  private static cachedDirtyTick: number = -1;
  /** r751：在飞的扫描任务（并发调用合并到同一次扫描） */
  private static scanTask: Promise<ListedFile[]> | null = null;

  static kindOf(ext: string): FileKind {
    if (VIDEO_EXTS.includes(ext)) {
      return FileKind.VIDEO;
    }
    if (PHOTO_EXTS.includes(ext)) {
      return FileKind.PHOTO;
    }
    if (AUDIO_EXTS.includes(ext)) {
      return FileKind.AUDIO;
    }
    return FileKind.OTHER;
  }

  /** 内部临时/诊断文件判定（文件页与文件夹页共用，不展示）：
   * 成品拷贝 .copytmp_<时间戳>_<随机>/.copybak_ 同款（进程被杀时
   * 残留，如 APP_FREEZE）、分片 .onedm-part-、日志导出与引擎诊断文件 */
  static isInternalTempName(name: string): boolean {
    const lower: string = name.toLowerCase();
    return (lower.startsWith('onedm-log-') && lower.endsWith('.txt')) ||
      lower.includes('.onedm-part-') ||
      new RegExp('\\.copy(tmp|bak)_[0-9]+_[0-9]+$').test(lower) ||
      new RegExp('^openssl-[0-9]+-[0-9]+\\.cnf$').test(lower) ||
      new RegExp('^aria2-[0-9]+-[0-9]+\\.log$').test(lower);
  }

  /** 过期拷贝残留清理：.copytmp 超过 30 分钟未更新视为进程被杀残留
   * 直接删（新鲜的可能正在拷贝，只隐藏不删）；.copybak 是落位前
   * 旧文件备份，目标已存在则删备份，目标缺失则改名恢复旧文件。 */
  private static async cleanStaleCopyTemp(path: string, name: string,
    mtimeMs: number): Promise<void> {
    const lower: string = name.toLowerCase();
    const isTmp: boolean = new RegExp('\\.copytmp_[0-9]+_[0-9]+$').test(lower);
    const isBak: boolean = new RegExp('\\.copybak_[0-9]+_[0-9]+$').test(lower);
    if (!isTmp && !isBak) {
      return;
    }
    if (Date.now() - mtimeMs < 30 * 60 * 1000) {
      return;
    }
    try {
      if (isBak) {
        const dest: string = path.replace(
          new RegExp('\\.copybak_[0-9]+_[0-9]+$', 'i'), '');
        let destExists: boolean = false;
        try {
          destExists = (await fs.stat(dest)).isFile();
        } catch (e) {
          destExists = false;
        }
        if (!destExists && dest.length > 0) {
          await fs.rename(path, dest);
          logInfo(`FileLister: 恢复拷贝备份残留 ${name} -> ${dest}`);
          return;
        }
      }
      await fs.unlink(path);
      logInfo(`FileLister: 清理过期拷贝临时文件 ${name}`);
    } catch (e) {
      logWarn(`FileLister: 清理拷贝残留失败 ${name}: ${(e as Error).message || ''}`);
    }
  }

  /**
   * r751：秒开快照——内存缓存与当前 filesDirtyTick 对得上（或刚从
   * 磁盘快照载入、尚未对账）时直接回缓存；否则尝试读
   * filesDir/file-list-cache.json 快照载入内存（cachedDirtyTick=-2，
   * 下一次 listDownloadDir 仍会真扫对账）。无缓存/快照损坏回 null，
   * 调用方照常走 refresh。进文件页先显快照、不再先闪「加载中」。
   */
  static peekCached(context?: common.Context): ListedFile[] | null {
    const dirtyTick: number = AppStorage.get<number>('filesDirtyTick') ?? 0;
    if (FileLister.cachedFiles !== null &&
      (FileLister.cachedDirtyTick === dirtyTick || FileLister.cachedDirtyTick === -2)) {
      return FileLister.cachedFiles;
    }
    if (!context) {
      return null;
    }
    try {
      const text: string = fs.readTextSync(`${context.filesDir}/file-list-cache.json`);
      const parsed: FileSnapshot = JSON.parse(text) as FileSnapshot;
      if (parsed.version !== 1 || !Array.isArray(parsed.files)) {
        return null;
      }
      const out: ListedFile[] = [];
      for (const row of parsed.files) {
        if (typeof row.name !== 'string' || typeof row.path !== 'string' ||
          row.path.length === 0 || FileLister.isInternalTempName(row.name)) {
          continue;
        }
        const listed: ListedFile = new ListedFile(row.name, row.path,
          typeof row.size === 'number' ? row.size : 0,
          typeof row.mtime === 'number' ? row.mtime : 0);
        listed.folderLabel = typeof row.folderLabel === 'string' ? row.folderLabel : '';
        out.push(listed);
      }
      FileLister.cachedFiles = out;
      FileLister.cachedDirtyTick = -2;
      logInfo(`[文件快照] 秒开载入 files=${out.length}`);
      return out;
    } catch (e) {
      return null;
    }
  }

  /** r751：扫描结果落盘快照（供下次冷启动 peekCached 秒开）；失败静默 */
  private static saveSnapshot(context: common.Context | undefined,
    files: ListedFile[]): void {
    if (!context) {
      return;
    }
    try {
      const rows: FileSnapshotRow[] = files.map((f: ListedFile): FileSnapshotRow => {
        return {
          name: f.name,
          path: f.path,
          size: f.size,
          mtime: f.mtime,
          folderLabel: f.folderLabel
        };
      });
      const payload: FileSnapshot = { version: 1, savedAt: Date.now(), files: rows };
      const file: fs.File = fs.openSync(`${context.filesDir}/file-list-cache.json`,
        fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try {
        writeTextFully(file.fd, JSON.stringify(payload));
      } finally {
        fs.closeSync(file);
      }
    } catch (e) {
      // 快照只是秒开优化，写失败不影响列表本身
    }
  }

  /**
   * 列出下载目录里的文件（最新修改在前）。
   * r751：内存缓存 + 扫描合并——filesDirtyTick 未变且缓存目录集包含
   * 当前公共目录时直接回缓存；已有扫描在飞时合并等待同一次；
   * force=true 时等在飞扫描落定后强制重扫。公共目录尚未确立时先
   * ensurePublicDirPath 确立（失败降级只扫沙箱）。
   */
  /** r831：外部已改动下载目录（文件页删散文件走回收站、不经引擎
   * emitRemoved 递增脏标记）时作废内存缓存——原 deleteSelected 后
   * refresh() 命中旧缓存，已删行残影留到重启才消失。递增脏标记 +
   * 清内存缓存，下一次 listDownloadDir 必真扫并重写磁盘快照 */
  static invalidateCache(): void {
    AppStorage.setOrCreate<number>('filesDirtyTick',
      (AppStorage.get<number>('filesDirtyTick') ?? 0) + 1);
    FileLister.cachedFiles = null;
    FileLister.cachedKey = '';
    FileLister.cachedDirtyTick = -1;
  }

  static async listDownloadDir(context?: common.Context,
    force: boolean = false): Promise<ListedFile[]> {
    if (!force) {
      const dirtyTick: number = AppStorage.get<number>('filesDirtyTick') ?? 0;
      let pub: string = PublicDownloadDir.resolveDir();
      if (pub.length === 0 && context) {
        try {
          await PublicDownloadDir.ensurePublicDirPath(context as common.UIAbilityContext);
        } catch (e) {
          logWarn(`FileLister: 确立公共目录失败，降级只扫沙箱: ${(e as Error).message}`);
        }
        pub = PublicDownloadDir.resolveDir();
      }
      const keyOk: boolean = pub.length === 0 ||
        FileLister.cachedKey.split('|').includes(pub);
      if (keyOk && FileLister.cachedFiles !== null &&
        FileLister.cachedDirtyTick === dirtyTick) {
        return FileLister.cachedFiles;
      }
      if (FileLister.scanTask !== null) {
        return FileLister.scanTask;
      }
      const task: Promise<ListedFile[]> = FileLister.scanDownloadDir(context, dirtyTick);
      FileLister.scanTask = task;
      try {
        return await task;
      } finally {
        if (FileLister.scanTask === task) {
          FileLister.scanTask = null;
        }
      }
    }
    if (FileLister.scanTask !== null) {
      try {
        await FileLister.scanTask;
      } catch (e) {
        // 在飞扫描失败不挡强制重扫
      }
      return FileLister.listDownloadDir(context, true);
    }
    const dirtyTick: number = AppStorage.get<number>('filesDirtyTick') ?? 0;
    const task: Promise<ListedFile[]> = FileLister.scanDownloadDir(context, dirtyTick);
    FileLister.scanTask = task;
    try {
      return await task;
    } finally {
      if (FileLister.scanTask === task) {
        FileLister.scanTask = null;
      }
    }
  }

  /**
   * 真扫描（r261 起口径）：同时列公共下载目录与沙箱下载目录并合并——
   * 下载默认落沙箱（公共目录未确立时走 MediaHelper 的沙箱保底），
   * 只列公共目录会让已下载好的文件在文件页看不见。
   * r751 去重口径（审查表 FileLister:248 ✅）：按「相对路径+大小」
   * 去重且只合并跨根目录的同一文件（公共副本与沙箱本体），不同
   * 子目录的同名文件不再互相隐藏。递归进子目录（r264）；排除日志
   * 导出与引擎临时文件。扫完写内存缓存（空结果不缓存）+ 落盘快照。
   * r291 任务记录兜底见 collectFromTasks。
   */
  private static async scanDownloadDir(context: common.Context | undefined,
    dirtyTick: number): Promise<ListedFile[]> {
    const dirs: string[] = [];
    // 公共目录（导出副本）放前面：同文件跨根合并时优先用它
    const pub: string = PublicDownloadDir.resolveDir();
    if (pub.length > 0) {
      dirs.push(pub);
    }
    // 沙箱下载目录（下载默认落点）
    if (context) {
      try {
        const sandbox: string = MediaHelper.sandboxDownloadDir(context);
        if (sandbox.length > 0 && sandbox !== pub) {
          dirs.push(sandbox);
        }
      } catch (e) {
        // 沙箱目录拿不到就只列公共目录
      }
    }
    const out: ListedFile[] = [];
    const seen: Map<string, string> = new Map<string, string>();
    logInfo(`FileLister: 待扫描目录 ${JSON.stringify(dirs)}`);
    for (const dir of dirs) {
      const before: number = out.length;
      await FileLister.collectDir(dir, dir, out, seen, 0);
      logInfo(`FileLister: 目录 ${dir} 扫到 ${out.length - before} 个文件`);
    }
    const scanned: number = out.length;
    const taskAdded: number = await FileLister.collectFromTasks(out);
    logInfo(`FileLister: 目录扫描 ${scanned} 个，任务记录补入 ${taskAdded} 个，合计 ${out.length} 个`);
    out.sort((a: ListedFile, b: ListedFile) => b.mtime - a.mtime);
    FileLister.cachedFiles = out;
    FileLister.cachedKey = dirs.join('|');
    FileLister.cachedDirtyTick = out.length > 0 ? dirtyTick : -1;
    if (out.length > 0) {
      FileLister.saveSnapshot(context, out);
    }
    return out;
  }

  /**
   * r291：任务记录兜底。目录扫描在真机上可能整体落空（公共目录原始路径无授权时
   * listFile 直接失败、错误又被吞），但引擎的任务记录里有每个已下载文件的确切
   * filePath——逐个 stat，真实存在的文件补进列表，不论它落在哪个目录。
   * r751 去重口径：路径已收录的跳过；任务任一产物记录路径已收录的
   * 也跳过（同一任务的公共副本已在列表里，不再补沙箱本体）；不再按
   * 文件名全局去重（不同目录同名文件互不隐藏）。应用自己的日志
   * 导出文件同样排除。返回补入的条数。
   */
  private static async collectFromTasks(out: ListedFile[]): Promise<number> {
    let added: number = 0;
    let tasks: DownloadTaskInfo[];
    try {
      tasks = DownloadEngine.getInstance().getAllTasks();
    } catch (e) {
      const be: BusinessError = e as BusinessError;
      logWarn(`FileLister: 读任务记录失败 code=${be.code} message=${be.message}`);
      return 0;
    }
    const paths: Set<string> = new Set<string>();
    for (const f of out) {
      paths.add(f.path);
    }
    for (const t of tasks) {
      if (!t.filePath || t.filePath.length === 0) {
        continue;
      }
      if (paths.has(t.filePath)) {
        continue;
      }
      if (FileLister.artifactPathKnown(t, paths)) {
        continue;
      }
      let st: fs.Stat;
      try {
        st = await fs.stat(t.filePath);
      } catch (e) {
        continue;
      }
      if (!st.isFile()) {
        continue;
      }
      const name: string = t.fileName.length > 0
        ? t.fileName
        : t.filePath.substring(t.filePath.lastIndexOf('/') + 1);
      if (FileLister.isInternalTempName(name)) {
        continue;
      }
      paths.add(t.filePath);
      const listed: ListedFile = new ListedFile(name, t.filePath, st.size, st.mtime * 1000);
      // r491：任务兜底补入的文件若正处在分类子文件夹里，同样标出归属
      const parentName: string = t.filePath.substring(0, t.filePath.lastIndexOf('/'));
      const folderName: string = parentName.substring(parentName.lastIndexOf('/') + 1);
      if (FILE_CATEGORIES.includes(folderName)) {
        listed.folderLabel = folderName;
      }
      out.push(listed);
      added++;
    }
    return added;
  }

  /** r751：任务产物记录里任一路径已在列表中（等价引擎 artifactsOf 的
   * path 集合核对，本地解析 artifactPathsJson，脏数据按无记录处理） */
  private static artifactPathKnown(task: DownloadTaskInfo, paths: Set<string>): boolean {
    try {
      const parsed: Object = JSON.parse(task.artifactPathsJson) as Object;
      if (!Array.isArray(parsed)) {
        return false;
      }
      for (const item of parsed as Object[]) {
        const rec: ArtifactPathRow = item as ArtifactPathRow;
        if (typeof rec.path === 'string' && paths.has(rec.path)) {
          return true;
        }
      }
      return false;
    } catch (e) {
      return false;
    }
  }

  /** 递归列一个目录：文件进列表，子目录递归（跳过隐藏目录）；单个失败只跳过该项。
   * r491：root 为本次扫描的根目录，子文件夹里的文件据此算 folderLabel。
   * r751：stat 按 8 个一批并行；seen 为「相对路径:大小 → 首见根目录」，
   * 同键且来自不同根目录才合并（公共副本/沙箱本体），同根不合并；
   * 排除引擎临时文件（.onedm-part- 分片、openssl-*.cnf、aria2-*.log） */
  private static async collectDir(dir: string, root: string, out: ListedFile[],
    seen: Map<string, string>, depth: number): Promise<void> {
    // 递归深度上限，防止符号链接循环
    if (depth > 8) {
      return;
    }
    let names: string[];
    try {
      names = await fs.listFile(dir);
    } catch (e) {
      // r291 诊断：以前这里静默返回，公共目录无授权时整个列表为空也看不出原因；
      // 记下错误码/信息，导出运行日志即可定位（行为不变，仍只跳过该目录）
      const be: BusinessError = e as BusinessError;
      logWarn(`FileLister: listFile 失败 dir=${dir} depth=${depth} code=${be.code} message=${be.message}`);
      return;
    }
    const stats: (fs.Stat | null)[] = new Array<fs.Stat | null>(names.length).fill(null);
    for (let base: number = 0; base < names.length; base += 8) {
      const batch: Promise<void>[] = [];
      const end: number = Math.min(base + 8, names.length);
      for (let i: number = base; i < end; i++) {
        const idx: number = i;
        batch.push(fs.stat(`${dir}/${names[idx]}`).then((st: fs.Stat) => {
          stats[idx] = st;
        }).catch(() => {
          // 单个 stat 失败留 null，下方跳过该项
        }));
      }
      await Promise.all(batch);
    }
    for (let i: number = 0; i < names.length; i++) {
      const name: string = names[i];
      // 跳过隐藏项（. 开头）
      if (name.startsWith('.')) {
        continue;
      }
      const path: string = `${dir}/${name}`;
      const st: fs.Stat | null = stats[i];
      if (st === null) {
        continue;
      }
      if (st.isDirectory()) {
        await FileLister.collectDir(path, root, out, seen, depth + 1);
        continue;
      }
      if (!st.isFile()) {
        continue;
      }
      // 排除应用自己的日志导出与引擎临时文件（诊断/中间文件，不是下载）；
      // 过期 .copytmp/.copybak 残留顺手清理（进程被杀时拷贝没收尾）
      if (FileLister.isInternalTempName(name)) {
        await FileLister.cleanStaleCopyTemp(path, name, st.mtime * 1000);
        continue;
      }
      const rel: string = path.substring(root.length).replace(/^\/+/, '');
      const key: string = `${rel}:${st.size}`;
      const existingRoot: string | undefined = seen.get(key);
      if (existingRoot !== undefined && existingRoot !== root) {
        continue;
      }
      if (existingRoot === undefined) {
        seen.set(key, root);
      }
      const listed: ListedFile = new ListedFile(name, path, st.size, st.mtime * 1000);
      // r491：不在根目录直下时标出相对子文件夹（如「视频」），文件页小字展示
      if (dir !== root && dir.startsWith(root + '/')) {
        listed.folderLabel = dir.substring(root.length + 1);
      }
      out.push(listed);
    }
  }

  /** 按筛选统计数量 */
  static countByKind(files: ListedFile[]): FileKindCounts {
    const c: FileKindCounts = { all: files.length, video: 0, photo: 0, audio: 0, other: 0 };
    for (const f of files) {
      if (f.kind === FileKind.VIDEO) {
        c.video++;
      } else if (f.kind === FileKind.PHOTO) {
        c.photo++;
      } else if (f.kind === FileKind.AUDIO) {
        c.audio++;
      } else {
        c.other++;
      }
    }
    return c;
  }

  /** 按筛选过滤 */
  static filter(files: ListedFile[], kind: string, keyword: string): ListedFile[] {
    const kw: string = keyword.trim().toLowerCase();
    return files.filter((f: ListedFile) => {
      if (kind === 'video' && f.kind !== FileKind.VIDEO) {
        return false;
      }
      if (kind === 'photo' && f.kind !== FileKind.PHOTO) {
        return false;
      }
      if (kind === 'audio' && f.kind !== FileKind.AUDIO) {
        return false;
      }
      if (kind === 'other' && f.kind !== FileKind.OTHER) {
        return false;
      }
      if (kw.length > 0 && !f.name.toLowerCase().includes(kw)) {
        return false;
      }
      return true;
    });
  }

  /** 按扩展名猜内容类型（下载配置弹窗用） */
  static contentTypeOf(ext: string): string {
    const kind: FileKind = FileLister.kindOf(ext);
    if (kind === FileKind.VIDEO) {
      return ext === 'mkv' ? 'video/x-matroska' : (ext === 'webm' ? 'video/webm' : 'video/mp4');
    }
    if (kind === FileKind.PHOTO) {
      return ext === 'png' ? 'image/png' : (ext === 'gif' ? 'image/gif' : 'image/jpeg');
    }
    if (kind === FileKind.AUDIO) {
      return ext === 'm4a' ? 'audio/mp4' : 'audio/mpeg';
    }
    return 'application/octet-stream';
  }
}
