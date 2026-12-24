/**
 * 媒体与文件助手（原创实现）
 * 对应原 1DM 的系统集成功能：媒体扫描（把下载好的音视频登记到系统媒体库）、
 * 临时文件清理、打开下载好的文件（鸿蒙没有 APK 安装，用系统应用打开文件代替）。
 * 鸿蒙应用沙箱内文件需先移到公共目录或用文件选择器导出，这里用“导出到公共下载目录”实现。
 *
 * r751 口径：导出一律先占名（uniqueExportName + reservedExportPaths 预留），
 * 同名不截断已有文件、自动改名；源/目标同文件按规范化路径+URI 还原判定；
 * 相册登记带指纹映射（uri|size|mtime，认领资产加 |adopted）与在途去重；
 * 映射/队列/开关 JSON 原子保存、损坏隔离不缓存，防空表覆盖原记录。
 */
import fs from '@ohos.file.fs';
import util from '@ohos.util';
import common from '@ohos.app.ability.common';
import picker from '@ohos.file.picker';
import fileUri from '@ohos.file.fileuri';
import wantConstant from '@ohos.app.ability.wantConstant';
import photoAccessHelper from '@ohos.file.photoAccessHelper';
import abilityAccessCtrl from '@ohos.abilityAccessCtrl';
import bundleManager from '@ohos.bundle.bundleManager';
import dataSharePredicates from '@ohos.data.dataSharePredicates';
import uniformTypeDescriptor from '@ohos.data.uniformTypeDescriptor';
import { BusinessError } from '@ohos.base';
import { PublicDownloadDir } from './PublicDownloadDir';
import { logInfo, logWarn } from '../utils/Logger';
import { readFullyExact, writeTextFully } from '../utils/FsIo';

/**
 * exportToPublicDir 的返回：path 为导出后的原始路径（'' 表示未导出），
 * cancelled 表示用户是否在保存界面点了取消（调用方据此决定不要再弹选择器）。
 */
/** 多选另存一条：源路径 + 目标文件名 */
export interface SavePickerItem {
  filePath: string;
  fileName: string;
}

export interface PublicExportResult {
  path: string;
  cancelled: boolean;
  /** 选择器签发的原始文件 URI（手机 DEFAULT 模式 save 返回的文档 URI，file://docs/... 形式）；平板/兜底为空串 */
  uri: string;
}

/** r710：一条待补登相册的文件（后台转完码、但当时无相册写入权限而排队）。 */
export interface PendingGalleryItem {
  path: string;
  name: string;
  /** 'video' 或 'image' */
  kind: string;
}

/** r618：同步删相册副本结果。failedPaths 为有映射但未删掉的源路径
 * （含系统弹窗取消/权限未授权/无上下文）；调用方据此中止对应任务删除，
 * 保证相册与软件内状态一致。开关关闭/无映射时 failedPaths 为空。 */
export interface GalleryDeleteResult {
  failedPaths: string[];
  removedCount: number;
}

/** 相册资产查询结果：ok=false 表示查询失败（未知，不删不重登） */
interface GalleryAssetQuery {
  ok: boolean;
  uris: string[];
}

export class MediaHelper {
  /** 导出/备份临时名序号 */
  private static exportSeq: number = 0;
  /** 正在导出的目标路径预留集（规范化路径），防并发同名互截 */
  private static reservedExportPaths: Set<string> = new Set<string>();
  /** 相册登记在途表（video:/image: + 源路径 → 登记 Promise），同文件只建一份副本 */
  private static galleryInflight: Map<string, Promise<string | boolean>> =
    new Map<string, Promise<string | boolean>>();
  /** 正在删相册副本的源路径计数，登记与之相撞时排队待补登 */
  private static galleryDeletingPaths: Map<string, number> = new Map<string, number>();
  /** 本应用登记过的临时文件（规范化路径）；清理只认登记过的与应用专属命名 */
  private static registeredTempPaths: Set<string> = new Set<string>();

  /** 规范化路径：去空段/. 段，.. 回退一层，统一成 /a/b 形状 */
  private static normalizePath(path: string): string {
    const parts: string[] = [];
    for (const seg of path.split('/')) {
      if (seg.length === 0 || seg === '.') {
        continue;
      }
      if (seg === '..') {
        parts.pop();
      } else {
        parts.push(seg);
      }
    }
    return `/${parts.join('/')}`;
  }

  /**
   * 源与目标是不是同一个文件（审查 211）：字符串相等、或目标是文档 URI
   * 还原成原始路径后规范化相等，都算同一文件——绝不能拿 TRUNC 打开它。
   */
  private static isSameFile(srcPath: string, dest: string): boolean {
    if (dest === srcPath) {
      return true;
    }
    const destPath: string = dest.startsWith('file://')
      ? MediaHelper.fileUriToPath(dest) : dest;
    if (destPath.length === 0) {
      return false;
    }
    return MediaHelper.normalizePath(destPath) === MediaHelper.normalizePath(srcPath);
  }

  /** 预留一个导出目标路径；已被预留返回 false */
  private static reserveExportPath(path: string): boolean {
    const key: string = MediaHelper.normalizePath(path);
    if (key.length === 0 || MediaHelper.reservedExportPaths.has(key)) {
      return false;
    }
    MediaHelper.reservedExportPaths.add(key);
    return true;
  }

  private static releaseExportPath(path: string): void {
    MediaHelper.reservedExportPaths.delete(MediaHelper.normalizePath(path));
  }

  /** 源文件是不是存在的普通文件 */
  private static isRegularFile(path: string): boolean {
    try {
      return fs.statSync(path).isFile();
    } catch (e) {
      logWarn(`检查源文件失败: ${path}, ${(e as Error).message}`);
      return false;
    }
  }

  /**
   * 同名自动改名：原名可用就用原名，否则 name (1).ext … (999)，
   * 再不行时间戳+序号+随机数兜底。taken 由调用方按目标目录判定。
   */
  private static uniqueExportName(fileName: string,
    taken: (name: string) => boolean): string {
    if (!taken(fileName)) {
      return fileName;
    }
    const dot: number = fileName.lastIndexOf('.');
    const base: string = dot > 0 ? fileName.substring(0, dot) : fileName;
    const ext: string = dot > 0 ? fileName.substring(dot) : '';
    for (let i: number = 1; i < 1000; i++) {
      const cand: string = `${base} (${i})${ext}`;
      if (!taken(cand)) {
        return cand;
      }
    }
    let cand: string = fileName;
    for (let i: number = 0; i < 1000; i++) {
      MediaHelper.exportSeq++;
      const rand: number = Math.floor(Math.random() * 1000000000);
      cand = `${base} (${Date.now()}-${MediaHelper.exportSeq}-${rand})${ext}`;
      if (!taken(cand)) {
        return cand;
      }
    }
    return cand;
  }

  /**
   * 路径是否已被占用。accessSync 的布尔返回值必须看（审查 959）；
   * 抛异常按已占用处理（残余 154：宁可改名也不冒险截断）。
   */
  private static pathTaken(path: string): boolean {
    try {
      return fs.accessSync(path);
    } catch (e) {
      return true;
    }
  }

  /** 确保目录存在且确实是目录 */
  private static ensureDirectory(dir: string): boolean {
    try {
      fs.mkdirSync(dir, true);
    } catch (e) {
      // 已存在或创建失败，下面 stat 定性
    }
    try {
      return fs.statSync(dir).isDirectory();
    } catch (e) {
      return false;
    }
  }

  /** 探目标现有大小：普通文件回大小，否则 -1（选择器导出失败恢复用） */
  private static async probeDestSize(dest: string): Promise<number> {
    try {
      const stat: fs.Stat = await fs.stat(dest);
      return stat.isFile() ? stat.size : -1;
    } catch (e) {
      return -1;
    }
  }

  /**
   * 选择器导出失败后收尾：目标原本不存在（beforeSize<0）删残片；
   * 原本是空文件（=0）截回空；原本有内容（>0）writeFileToUri 已做
   * 备份恢复，这里不动。
   */
  private static async cleanupFailedPickerExport(destUri: string,
    beforeSize: number): Promise<void> {
    try {
      if (beforeSize < 0) {
        await fs.unlink(destUri);
        logInfo(`已清理选择器导出残片: ${destUri}`);
      } else if (beforeSize === 0) {
        const file: fs.File = await fs.open(destUri,
          fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
        await fs.close(file);
        logInfo(`选择器导出失败，目标已恢复为空文件: ${destUri}`);
      }
    } catch (e) {
      logWarn(`清理选择器导出残片失败: ${destUri}, ${(e as Error).message}`);
    }
  }

  /**
   * 导出文件到系统“下载”目录（文件管理器“下载”里直接可见）。
   * 手机走 tryExportPreset（静默写优先，不成走 DEFAULT 模式 save）；
   * 平板走原始路径拷贝。成品只一份：同名自动改名不截断已有文件。
   */
  static async exportToPublicDir(context: common.UIAbilityContext, filePath: string,
    fileName: string): Promise<PublicExportResult> {
    if (!MediaHelper.isRegularFile(filePath)) {
      logWarn(`导出到公共目录失败：源文件不存在或不是普通文件: ${filePath}`);
      return { path: '', uri: '', cancelled: false };
    }
    if (!PublicDownloadDir.isTabletSilent()) {
      return await MediaHelper.tryExportPreset(context, filePath, fileName);
    }
    let publicDir: string = PublicDownloadDir.resolveDir();
    if (publicDir.length === 0) {
      publicDir = await PublicDownloadDir.ensurePublicDirPath(context);
      if (publicDir.length === 0) {
        logWarn('系统下载目录未确立，无法导出到公共目录');
        return { path: '', uri: '', cancelled: false };
      }
    }
    const path: string = await MediaHelper.tryCopyToPublicDir(filePath, fileName, publicDir);
    if (path.length > 0) {
      return { path: path, uri: '', cancelled: false };
    }
    logWarn('导出到公共目录失败，重新取目录再试一次');
    const retryDir: string = await PublicDownloadDir.ensurePublicDirPath(context);
    if (retryDir.length === 0) {
      return { path: '', uri: '', cancelled: false };
    }
    const retryPath: string =
      await MediaHelper.tryCopyToPublicDir(filePath, fileName, retryDir);
    return { path: retryPath, uri: '', cancelled: false };
  }

  /**
   * 往已确立的公共目录拷一个文件（平板/沙箱式路径导出）：
   * 先占名预留，同名改名；异步分块写不堵 UI（审查 102）；
   * 失败只清自己建的残片。
   */
  private static async tryCopyToPublicDir(filePath: string, fileName: string,
    publicDir: string): Promise<string> {
    if (!MediaHelper.ensureDirectory(publicDir)) {
      logWarn(`创建公共目录失败或路径不是目录: ${publicDir}`);
      return '';
    }
    const exportName: string = MediaHelper.uniqueExportName(fileName,
      (name: string): boolean => {
        const dest: string = `${publicDir}/${name}`;
        return MediaHelper.reservedExportPaths.has(MediaHelper.normalizePath(dest)) ||
          (MediaHelper.pathTaken(dest) && !MediaHelper.isSameFile(filePath, dest));
      });
    const dest: string = `${publicDir}/${exportName}`;
    if (!MediaHelper.reserveExportPath(dest)) {
      logWarn(`导出失败：目标路径正在使用: ${dest}`);
      return '';
    }
    let createdByUs: boolean = false;
    try {
      if (MediaHelper.isSameFile(filePath, dest)) {
        if (!MediaHelper.isRegularFile(filePath)) {
          logWarn(`导出失败：源文件不存在或不是普通文件: ${filePath}`);
          return '';
        }
        return dest;
      }
      if (MediaHelper.pathTaken(dest)) {
        logWarn(`导出失败：目标文件已存在: ${dest}`);
        return '';
      }
      createdByUs = true;
      const written: number = await MediaHelper.writeExportFileExclusive(filePath, dest);
      if (written >= 0) {
        logInfo(`已导出到系统下载目录: ${dest}`);
        return dest;
      }
      logWarn(`导出失败: 异步分块写入或大小校验失败: ${dest}`);
    } catch (e) {
      logWarn(`导出失败: ${(e as Error).message}`);
    } finally {
      if (createdByUs && MediaHelper.pathTaken(dest) &&
        !MediaHelper.isSameFile(filePath, dest)) {
        // 成功时 dest 是成品不能删；只有失败路径走到这里且 dest 是残片才清。
        // writeExportFileExclusive 失败不落 dest，dest 存在只可能是竞态新文件，不动。
      }
      MediaHelper.releaseExportPath(dest);
    }
    return '';
  }

  /**
   * 残余 154 补完：静默导出先写同目录唯一临时文件，写完校验大小后
   * 再 rename 到已预留的目标名；目标在拷贝期间被别人占了就放弃提交
   * （删临时文件、返回 -1 让上层改名重试/走选择器），绝不 TRUNC
   * 已有同名文件。临时文件登记在册，cleanTempFiles 不会误删在途份。
   */
  private static async writeExportFileExclusive(filePath: string,
    destPath: string): Promise<number> {
    if (MediaHelper.isSameFile(filePath, destPath)) {
      return MediaHelper.writeFileToUri(filePath, destPath);
    }
    MediaHelper.exportSeq++;
    const tmpPath: string =
      `${destPath}.onedm-export-${Date.now()}-${MediaHelper.exportSeq}.tmp`;
    MediaHelper.registerTempFile(tmpPath);
    try {
      const written: number = await MediaHelper.writeFileToUri(filePath, tmpPath);
      if (written < 0) {
        return -1;
      }
      if (MediaHelper.pathTaken(destPath)) {
        logWarn(`导出目标在写入期间已被占用，放弃提交: ${destPath}`);
        return -1;
      }
      fs.renameSync(tmpPath, destPath);
      return written;
    } catch (e) {
      logWarn(`导出提交失败: ${destPath}, ${(e as Error).message}`);
      return -1;
    } finally {
      try {
        if (fs.accessSync(tmpPath)) {
          fs.unlinkSync(tmpPath);
        }
      } catch (e) {
        // 临时文件已提交或已清理
      }
      MediaHelper.unregisterTempFile(tmpPath);
    }
  }

  /** 登记一个本应用临时文件（清理时只认登记过的与应用专属命名） */
  static registerTempFile(path: string): void {
    if (path.length > 0) {
      MediaHelper.registeredTempPaths.add(MediaHelper.normalizePath(path));
    }
  }

  static unregisterTempFile(path: string): void {
    MediaHelper.registeredTempPaths.delete(MediaHelper.normalizePath(path));
  }

  /**
   * r196：按官方文档把 DOWNLOAD 模式文件夹 URI + 文件名转成原始路径。
   * 文件名那段先 encodeURIComponent，再 new fileUri.FileUri(...).path 还原。
   */
  private static trySilentExportPath(dirUri: string, fileName: string): string {
    try {
      const fileUriStr: string = `${dirUri}/${encodeURIComponent(fileName)}`;
      const p: string = new fileUri.FileUri(fileUriStr).path;
      return p ?? '';
    } catch (e) {
      logWarn(`静默导出路径转换失败: ${(e as Error).message}`);
      return '';
    }
  }

  /**
   * 手机导出：DOWNLOAD 模式静默取文件夹 URI，先试静默写（占名改名、
   * 预留、临时文件提交，不弹选择器）；不成再 DEFAULT 模式 save 预置
   * defaultFilePathUri + newFileNames 拿系统签发 URI 写。写失败重新
   * 取目录重试一次；用户取消直接返回 cancelled，不再弹。
   */
  private static async tryExportPreset(context: common.UIAbilityContext, filePath: string,
    fileName: string): Promise<PublicExportResult> {
    for (let attempt: number = 0; attempt < 2; attempt++) {
      const dirUri: string = await PublicDownloadDir.ensurePublicDirUri(context);
      if (dirUri.length === 0) {
        logWarn('系统下载目录未确立，无法导出到公共目录');
        if (attempt === 0) {
          logWarn('导出到公共目录失败，重新取目录再试一次');
          continue;
        }
        return { path: '', uri: '', cancelled: false };
      }
      const exportName: string = MediaHelper.uniqueExportName(fileName,
        (name: string): boolean => {
          const silent: string = MediaHelper.trySilentExportPath(dirUri, name);
          if (silent.length === 0) {
            return false;
          }
          return MediaHelper.reservedExportPaths.has(MediaHelper.normalizePath(silent)) ||
            (MediaHelper.pathTaken(silent) && !MediaHelper.isSameFile(filePath, silent));
        });
      const silentPath: string = MediaHelper.trySilentExportPath(dirUri, exportName);
      if (silentPath.length > 0) {
        if (MediaHelper.reserveExportPath(silentPath)) {
          let createdByUs: boolean = false;
          let completed: boolean = false;
          try {
            if (!MediaHelper.pathTaken(silentPath) ||
              MediaHelper.isSameFile(filePath, silentPath)) {
              createdByUs = !MediaHelper.pathTaken(silentPath);
              const written: number =
                await MediaHelper.writeExportFileExclusive(filePath, silentPath);
              if (written >= 0) {
                completed = true;
                logInfo(`静默导出成功：已写到系统下载目录: ${silentPath}，未弹保存选择器`);
                return {
                  path: silentPath,
                  uri: MediaHelper.toDocumentUri(silentPath),
                  cancelled: false
                };
              }
              logWarn('静默导出失败：写公共目录不成，改走保存选择器');
            } else {
              logWarn(`静默导出目标已存在，改走保存选择器: ${silentPath}`);
            }
          } catch (e) {
            logWarn(`静默导出失败，改走保存选择器: ${(e as Error).message}`);
          } finally {
            if (!completed && createdByUs && MediaHelper.pathTaken(silentPath) &&
              !MediaHelper.isSameFile(filePath, silentPath)) {
              try {
                await fs.unlink(silentPath);
              } catch (e) {
                logWarn(`清理静默导出残片失败: ${silentPath}, ${(e as Error).message}`);
              }
            }
            MediaHelper.releaseExportPath(silentPath);
          }
        } else {
          logWarn(`静默导出目标正在使用，改走保存选择器: ${silentPath}`);
        }
      }
      const opts: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
      opts.defaultFilePathUri = dirUri;
      opts.newFileNames = [fileName];
      const vp: picker.DocumentViewPicker = new picker.DocumentViewPicker(context);
      let uris: Array<string>;
      try {
        uris = await vp.save(opts);
      } catch (e) {
        logWarn(`保存选择器导出失败: ${(e as Error).message}`);
        return { path: '', uri: '', cancelled: false };
      }
      if (!uris || uris.length === 0) {
        logWarn('保存选择器：用户取消');
        return { path: '', uri: '', cancelled: true };
      }
      const destUri: string = uris[0];
      const beforeSize: number = await MediaHelper.probeDestSize(destUri);
      const written: number =
        await MediaHelper.writeFileToUri(filePath, destUri, context.filesDir);
      if (written < 0) {
        await MediaHelper.cleanupFailedPickerExport(destUri, beforeSize);
      }
      if (written >= 0) {
        // 审查 1170：URI 转路径失败不算导出失败，签发 URI 本身有效
        const destPath: string = MediaHelper.fileUriToPath(destUri);
        logInfo(`已导出到系统下载目录: ${destPath.length > 0 ? destPath : destUri}`);
        return { path: destPath, uri: destUri, cancelled: false };
      }
      if (attempt === 0) {
        logWarn('导出到公共目录失败，重新取目录再试一次');
      }
    }
    return { path: '', uri: '', cancelled: false };
  }

  /**
   * 把源文件写到目标（路径或系统签发 URI），返回字节数，失败 -1。
   * 同文件直接返回大小不 TRUNC（审查 211）；目标已有内容时先备份到
   * 同目录 .onedm-backup- 临时名，覆盖失败恢复原文件，恢复也失败
   * 保留备份并报路径，绝不把已有文件写坏了还不吭声。
   */
  private static async writeFileToUri(filePath: string, destUri: string,
    backupDir: string = ''): Promise<number> {
    let srcSize: number = 0;
    try {
      const stat: fs.Stat = await fs.stat(filePath);
      if (!stat.isFile()) {
        logWarn(`导出失败：源文件不是普通文件: ${filePath}`);
        return -1;
      }
      srcSize = stat.size;
    } catch (e) {
      logWarn(`导出失败：检查源文件失败: ${filePath}, ${(e as Error).message}`);
      return -1;
    }
    if (MediaHelper.isSameFile(filePath, destUri)) {
      return srcSize;
    }
    let destSize: number = -1;
    try {
      destSize = (await fs.stat(destUri)).size;
    } catch (e) {
      destSize = -1;
      logWarn(`无法获取导出目标大小，按新目标处理: ${destUri}, ${(e as Error).message}`);
    }
    if (destSize <= 0) {
      return await MediaHelper.copyFileToDest(filePath, destUri);
    }
    const destPath: string = destUri.startsWith('file://')
      ? MediaHelper.fileUriToPath(destUri) : destUri;
    if (destPath.length === 0) {
      logWarn(`导出失败：无法确定已有目标的备份路径: ${destUri}`);
      return -1;
    }
    MediaHelper.exportSeq++;
    // 选择器 URI 只授权文件本身（官方：临时读写），同目录建备份文件会因无
    // 创建权限失败——备份改落应用沙箱 backupDir；原始路径目标仍同目录备份。
    const backupPath: string = destUri.startsWith('file://') && backupDir.length > 0
      ? `${backupDir}/.onedm-backup-${Date.now()}-${MediaHelper.exportSeq}`
      : `${destPath}.onedm-backup-${Date.now()}-${MediaHelper.exportSeq}`;
    if (MediaHelper.pathTaken(backupPath) ||
      MediaHelper.isSameFile(filePath, backupPath) ||
      MediaHelper.isSameFile(destUri, backupPath)) {
      logWarn(`导出失败：备份路径已被占用: ${backupPath}`);
      return -1;
    }
    MediaHelper.registerTempFile(backupPath);
    try {
      const backed: number = await MediaHelper.copyFileToDest(destUri, backupPath);
      if (backed < 0 || backed !== destSize) {
        logWarn(`导出失败：备份失败或大小不一致，未覆盖原文件: ${destUri}，` +
          `备份 ${backed} 字节，原文件 ${destSize} 字节`);
        try {
          if (MediaHelper.pathTaken(backupPath)) {
            await fs.unlink(backupPath);
          }
        } catch (e) {
          logWarn(`清理备份残片失败: ${backupPath}, ${(e as Error).message}`);
        }
        return -1;
      }
      const written: number = await MediaHelper.copyFileToDest(filePath, destUri);
      if (written >= 0) {
        try {
          await fs.unlink(backupPath);
        } catch (e) {
          logWarn(`导出成功但清理备份失败: ${backupPath}, ${(e as Error).message}`);
        }
        return written;
      }
      logWarn(`导出覆盖失败，正在恢复原文件: ${destUri}`);
      const restored: number = await MediaHelper.copyFileToDest(backupPath, destUri);
      if (restored === destSize) {
        try {
          await fs.unlink(backupPath);
        } catch (e) {
          logWarn(`原文件已恢复但清理备份失败: ${backupPath}, ${(e as Error).message}`);
        }
        logWarn(`导出失败，已恢复原文件: ${destUri}`);
      } else {
        logWarn(`导出失败且原文件恢复失败，已保留备份: ${backupPath}，` +
          `恢复 ${restored} 字节，原文件 ${destSize} 字节`);
      }
      return -1;
    } finally {
      MediaHelper.unregisterTempFile(backupPath);
    }
  }

  /**
   * 异步分块拷贝（1MB/块，offset 随已读递增，循环以源大小为界，
   * 写超/短读都报错）。关闭失败也算失败，避免半成品报成功。
   */
  private static async copyFileToDest(srcPath: string, dest: string): Promise<number> {
    let srcFile: fs.File | null = null;
    let dstFile: fs.File | null = null;
    let result: number = -1;
    try {
      const stat: fs.Stat = await fs.stat(srcPath);
      if (!stat.isFile()) {
        throw new Error(`复制源不是普通文件: ${srcPath}`);
      }
      const srcSize: number = stat.size;
      srcFile = await fs.open(srcPath, fs.OpenMode.READ_ONLY);
      // 官方保存用户文件指导：Picker 返回 URI 只具备临时读写权限，打开只用
      // READ_WRITE（预置空文件已存在）；带 CREATE 打开会被拒（多选另存全失败
      // 根因）。原始路径目标才 CREATE。
      dstFile = dest.startsWith('file://')
        ? await fs.open(dest, fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC)
        : await fs.open(dest,
          fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      const buf: ArrayBuffer = new ArrayBuffer(1024 * 1024);
      let total: number = 0;
      while (total < srcSize) {
        const toRead: number = Math.min(buf.byteLength, srcSize - total);
        const read: number = await fs.read(srcFile.fd, buf,
          { offset: total, length: toRead });
        if (read <= 0) {
          throw new Error(`读取源文件失败：未到文件尾就读不到数据（已读 ${total} 字节，` +
            `源文件 ${srcSize} 字节）`);
        }
        let written: number = 0;
        while (written < read) {
          const chunk: ArrayBuffer = buf.slice(written, read);
          const n: number = await fs.write(dstFile.fd, chunk);
          if (n <= 0) {
            throw new Error('写入文件失败');
          }
          written += n;
        }
        total += read;
        if (total > srcSize) {
          throw new Error(`导出文件大小超过源文件: 已写 ${total} 字节，源文件 ${srcSize} 字节`);
        }
      }
      if (total !== srcSize) {
        throw new Error(`导出文件大小不一致: 已写 ${total} 字节，源文件 ${srcSize} 字节`);
      }
      result = total;
    } catch (e) {
      logWarn(`导出失败: ${(e as Error).message}`);
      result = -1;
    } finally {
      if (srcFile !== null) {
        try {
          await fs.close(srcFile);
        } catch (e) {
          logWarn(`关闭复制源文件失败: ${srcPath}, ${(e as Error).message}`);
        }
      }
      if (dstFile !== null) {
        try {
          await fs.close(dstFile);
        } catch (e) {
          logWarn(`关闭复制目标文件失败: ${dest}, ${(e as Error).message}`);
          result = -1;
        }
      }
    }
    return result;
  }

  /**
   * r573：文件是否已在公共下载目录（系统媒体扫描会索引它，「所有视频」里
   * 能看到这一份）。单一正本口径见 shouldSkipGalleryCopy 注释。
   * 公开给 DownloadEngine 的存量补注册/对账共用同一判定。
   */
  static isInPublicDownloadDir(filePath: string): boolean {
    const pub: string = PublicDownloadDir.resolveDir();
    if (pub.length > 0 && (filePath === pub || filePath.startsWith(pub + '/'))) {
      return true;
    }
    return filePath.includes('/Download/com.example.onedm.lite/');
  }

  /** 映射值里剥出资产 URI（值形状 uri|size|mtime[|adopted]，旧值纯 URI） */
  private static galleryUriOf(value: string): string {
    const bar: number = value.indexOf('|');
    return bar < 0 ? value : value.substring(0, bar);
  }

  /** 映射值：资产 URI + 源文件指纹（大小|mtime），指纹读不到保留纯 URI */
  private static galleryMapValue(sourcePath: string, assetUri: string): string {
    try {
      const stat: fs.Stat = fs.statSync(sourcePath);
      return `${assetUri}|${stat.size}|${stat.mtime}`;
    } catch (e) {
      logWarn(`相册副本源文件指纹读取失败，保留纯 URI: ${(e as Error).message}`);
      return assetUri;
    }
  }

  /** 摘掉一条失效映射并落盘 */
  private static pruneGalleryMapEntry(sourcePath: string, reason: string): void {
    const map: Map<string, string> | null = MediaHelper.galleryMap;
    if (map === null || !map.has(sourcePath)) {
      return;
    }
    map.delete(sourcePath);
    MediaHelper.saveGalleryMap();
    logInfo(`相册副本映射已失效清理（${reason}）: ${sourcePath}`);
  }

  private static isMissingFileError(e: Error): boolean {
    const msg: string = e.message ?? '';
    return msg.indexOf('13900002') >= 0 || msg.indexOf('No such file') >= 0;
  }

  /**
   * 核实映射里的相册副本还有效：源文件是普通文件、指纹大小一致
   * （mtime 变了只刷新指纹），返回资产 URI；失效摘映射返回 ''。
   */
  private static validGalleryUri(sourcePath: string): string {
    const value: string = MediaHelper.loadGalleryMap().get(sourcePath) ?? '';
    if (value.length === 0) {
      return '';
    }
    const uri: string = MediaHelper.galleryUriOf(value);
    if (uri.length === 0) {
      MediaHelper.pruneGalleryMapEntry(sourcePath, '映射为空');
      return '';
    }
    try {
      const stat: fs.Stat = fs.statSync(sourcePath);
      if (!stat.isFile() || stat.size <= 0) {
        MediaHelper.pruneGalleryMapEntry(sourcePath, '源文件无效');
        return '';
      }
      if (value.indexOf('|') >= 0) {
        const parts: string[] = value.split('|');
        if ((parts.length !== 3 && parts.length !== 4) ||
          parts[1].length === 0 || parts[2].length === 0) {
          MediaHelper.pruneGalleryMapEntry(sourcePath, '映射格式损坏');
          return '';
        }
        const size: number = Number(parts[1]);
        const mtime: number = Number(parts[2]);
        if (!Number.isFinite(size) || !Number.isFinite(mtime)) {
          MediaHelper.pruneGalleryMapEntry(sourcePath, '映射指纹损坏');
          return '';
        }
        if (size !== stat.size) {
          MediaHelper.pruneGalleryMapEntry(sourcePath, '源文件大小不符');
          return '';
        }
        if (mtime !== stat.mtime) {
          const map: Map<string, string> = MediaHelper.loadGalleryMap();
          const adopted: boolean = value.endsWith('|adopted');
          map.set(sourcePath,
            MediaHelper.galleryMapValue(sourcePath, uri) + (adopted ? '|adopted' : ''));
          MediaHelper.saveGalleryMap();
        }
      }
      return uri;
    } catch (e) {
      if (MediaHelper.isMissingFileError(e as Error)) {
        MediaHelper.pruneGalleryMapEntry(sourcePath, '源文件或相册资产不存在');
      } else {
        logWarn(`相册副本有效性核验失败: ${(e as Error).message}`);
      }
      return '';
    }
  }

  /**
   * 登记前去重门（审查 333 的在途去重在入口层）：
   * ① 已核实副本有效就不重复建副本；
   * ② 成品只一份——正本已在公共 Download 时，系统媒体扫描索引的
   *    就是这一份，相册/文件管理/软件内看的是同一个文件；再走
   *    createAsset 等于整份复制进媒体库，立刻变双份（真机实证：
   *    Download 一份 + 相册一份）。故公共目录正本一律跳过复制登记，
   *    也不写副本映射（删任务删正本，相册索引随文件消失）。
   *    只有正本还留在沙箱（公共目录未确立/移动失败）时才建相册副本，
   *    保证相册至少能看到。
   */
  private static shouldSkipGalleryCopy(filePath: string, fileName: string): boolean {
    if (MediaHelper.validGalleryUri(filePath).length > 0) {
      logInfo(`相册登记跳过（已核实副本有效，不重复建副本）: ${fileName}`);
      return true;
    }
    if (MediaHelper.isInPublicDownloadDir(filePath)) {
      logInfo(`相册登记跳过（成品只一份：正本已在公共 Download，` +
        `系统媒体扫描索引同一份，不复制进相册）: ${fileName}`);
      return true;
    }
    return false;
  }

  /**
   * 把下好的 mp4 视频登记进系统相册，返回资产 URI（''=未登记）。
   * 同源文件并发登记只跑一份（galleryInflight），其余等同一结果；
   * 正在删副本时排队待补登，不与删除打架。
   */
  static async registerVideoInGallery(context: common.UIAbilityContext,
    filePath: string, fileName: string): Promise<string> {
    MediaHelper.stashGalleryContext(context);
    if (MediaHelper.galleryDeletingPaths.has(filePath)) {
      MediaHelper.enqueuePendingGallery(filePath, fileName, 'video');
      return '';
    }
    const key: string = `video:${filePath}`;
    const inflight: Promise<string | boolean> | undefined =
      MediaHelper.galleryInflight.get(key);
    if (inflight !== undefined) {
      const result: string | boolean = await inflight;
      return typeof result === 'string' ? result : '';
    }
    const task: Promise<string> =
      MediaHelper.registerVideoInGalleryOnce(context, filePath, fileName);
    MediaHelper.galleryInflight.set(key, task);
    try {
      return await task;
    } finally {
      if (MediaHelper.galleryInflight.get(key) === task) {
        MediaHelper.galleryInflight.delete(key);
      }
    }
  }

  private static async registerVideoInGalleryOnce(context: common.UIAbilityContext,
    filePath: string, fileName: string): Promise<string> {
    MediaHelper.stashGalleryContext(context);
    if (!fileName.toLowerCase().endsWith('.mp4')) {
      return '';
    }
    let exists: boolean = false;
    try {
      exists = fs.accessSync(filePath);
    } catch (e) {
      logWarn(`视频源文件访问检查失败: ${(e as Error).message}`);
      exists = false;
    }
    if (!exists) {
      return '';
    }
    if (MediaHelper.shouldSkipGalleryCopy(filePath, fileName)) {
      // 已有有效副本回其 URI；公共 Download 正本回 ''（无副本、只一份）
      return MediaHelper.validGalleryUri(filePath);
    }
    // 后台不申请权限（鸿蒙禁止后台拉起授权弹窗）：未授权排队等回前台补登
    if (!MediaHelper.hasGalleryWritePermission()) {
      MediaHelper.enqueuePendingGallery(filePath, fileName, 'video');
      logInfo(`相册写入权限未授权，已排队待回前台补登: ${fileName}`);
      return '';
    }
    let assetUri: string = '';
    try {
      const helper: photoAccessHelper.PhotoAccessHelper =
        photoAccessHelper.getPhotoAccessHelper(context);
      // createAsset 的 title 不能含 . \ / : * ? " ' ` < > | { } [ ]，洗成下划线
      const rawTitle: string = fileName.substring(0, fileName.length - 4);
      let title: string = rawTitle.replace(/[.\\/\\\\:*?"'`<>|{}\[\]]/g, '_');
      if (title.trim().length === 0) {
        title = '视频';
      }
      assetUri = await helper.createAsset(photoAccessHelper.PhotoType.VIDEO, 'mp4',
        { title: title });
      const written: number = await MediaHelper.writeFileToUri(filePath, assetUri, context.filesDir);
      if (written < 0) {
        logWarn(`视频写进相册失败: ${fileName}`);
        // 审查 359：写失败删掉刚建的空/残缺资产，不留垃圾
        await MediaHelper.deleteGalleryAssetQuiet(context, assetUri);
        return '';
      }
      MediaHelper.recordGalleryCopy(context, filePath, assetUri);
      logInfo(`视频已登记进相册: ${fileName}（${written} 字节）`);
      return assetUri;
    } catch (e) {
      logWarn(`视频登记进相册失败: ${(e as Error).message}`);
      if (assetUri.length > 0) {
        await MediaHelper.deleteGalleryAssetQuiet(context, assetUri);
      }
      return '';
    }
  }

  /** 把下好的图片登记进系统相册（与视频同一套在途去重/排队口径） */
  static async registerImageInGallery(context: common.UIAbilityContext,
    filePath: string, fileName: string): Promise<boolean> {
    MediaHelper.stashGalleryContext(context);
    if (MediaHelper.galleryDeletingPaths.has(filePath)) {
      MediaHelper.enqueuePendingGallery(filePath, fileName, 'image');
      return false;
    }
    const key: string = `image:${filePath}`;
    const inflight: Promise<string | boolean> | undefined =
      MediaHelper.galleryInflight.get(key);
    if (inflight !== undefined) {
      const result: string | boolean = await inflight;
      return result === true;
    }
    const task: Promise<boolean> =
      MediaHelper.registerImageInGalleryOnce(context, filePath, fileName);
    MediaHelper.galleryInflight.set(key, task);
    try {
      return await task;
    } finally {
      if (MediaHelper.galleryInflight.get(key) === task) {
        MediaHelper.galleryInflight.delete(key);
      }
    }
  }

  private static async registerImageInGalleryOnce(context: common.UIAbilityContext,
    filePath: string, fileName: string): Promise<boolean> {
    MediaHelper.stashGalleryContext(context);
    const IMAGE_EXTS: Array<string> = ['jpg', 'jpeg', 'png', 'webp', 'gif', 'avif', 'bmp'];
    const dot: number = fileName.lastIndexOf('.');
    if (dot <= 0) {
      return false;
    }
    const extRaw: string = fileName.substring(dot + 1).toLowerCase();
    if (!IMAGE_EXTS.includes(extRaw)) {
      return false;
    }
    const ext: string = extRaw === 'jpeg' ? 'jpg' : extRaw;
    let exists: boolean = false;
    try {
      exists = fs.accessSync(filePath);
    } catch (e) {
      exists = false;
    }
    if (!exists) {
      return false;
    }
    if (MediaHelper.shouldSkipGalleryCopy(filePath, fileName)) {
      return true;
    }
    if (!MediaHelper.hasGalleryWritePermission()) {
      MediaHelper.enqueuePendingGallery(filePath, fileName, 'image');
      logInfo(`相册写入权限未授权，图片已排队待回前台补登: ${fileName}`);
      return false;
    }
    let assetUri: string = '';
    try {
      const helper: photoAccessHelper.PhotoAccessHelper =
        photoAccessHelper.getPhotoAccessHelper(context);
      const rawTitle: string = fileName.substring(0, dot);
      let title: string = rawTitle.replace(/[.\\/\\\\:*?"'`<>|{}\[\]]/g, '_');
      if (title.trim().length === 0) {
        title = '图片';
      }
      assetUri = await helper.createAsset(photoAccessHelper.PhotoType.IMAGE, ext,
        { title: title });
      const written: number = await MediaHelper.writeFileToUri(filePath, assetUri, context.filesDir);
      if (written < 0) {
        logWarn(`图片写进相册失败: ${fileName}`);
        await MediaHelper.deleteGalleryAssetQuiet(context, assetUri);
        return false;
      }
      MediaHelper.recordGalleryCopy(context, filePath, assetUri);
      logInfo(`图片已登记进相册: ${fileName}（${written} 字节）`);
      return true;
    } catch (e) {
      logWarn(`图片登记进相册失败: ${(e as Error).message}`);
      if (assetUri.length > 0) {
        await MediaHelper.deleteGalleryAssetQuiet(context, assetUri);
      }
      return false;
    }
  }

  /**
   * r894：SaveButton 安全控件点按后的显式保存到相册（华为官方
   * 《使用保存控件》：点按临时授权媒体库写入，API 20+ 授权 1 分钟，
   * 须在授权窗内调 createAsset；免 WRITE_IMAGEVIDEO 受限权限）。
   * 与自动登记不同：这是用户显式点按保存，故不走公共 Download
   * 「成品只一份」跳过门；但已有有效相册副本时不重复建，返回
   * 'exists'。成功返回资产 URI，失败/不支持返回 ''。
   * 调用方必须只在 SaveButtonOnClickResult.SUCCESS 后调本方法。
   */
  static async saveExplicitToGallery(context: common.UIAbilityContext,
    filePath: string, fileName: string): Promise<string> {
    MediaHelper.stashGalleryContext(context);
    const dot: number = fileName.lastIndexOf('.');
    if (dot <= 0) {
      return '';
    }
    const extRaw: string = fileName.substring(dot + 1).toLowerCase();
    const IMAGE_EXTS: Array<string> = ['jpg', 'jpeg', 'png', 'webp', 'gif', 'avif', 'bmp'];
    const isImage: boolean = IMAGE_EXTS.includes(extRaw);
    const isVideo: boolean = extRaw === 'mp4' || extRaw === 'mov';
    if (!isImage && !isVideo) {
      logWarn(`[r894] savebutton unsupported ext=${extRaw}: ${fileName}`);
      return '';
    }
    let exists: boolean = false;
    try {
      exists = fs.accessSync(filePath);
    } catch (e) {
      exists = false;
    }
    if (!exists) {
      logWarn(`[r894] savebutton source missing: ${fileName}`);
      return '';
    }
    if (MediaHelper.validGalleryUri(filePath).length > 0) {
      logInfo(`[r894] savebutton already in gallery: ${fileName}`);
      return 'exists';
    }
    const ext: string = extRaw === 'jpeg' ? 'jpg' : extRaw;
    let assetUri: string = '';
    try {
      const helper: photoAccessHelper.PhotoAccessHelper =
        photoAccessHelper.getPhotoAccessHelper(context);
      const rawTitle: string = fileName.substring(0, dot);
      let title: string = rawTitle.replace(/[.\\/\\\\:*?"'`<>|{}\[\]]/g, '_');
      if (title.trim().length === 0) {
        title = isImage ? '图片' : '视频';
      }
      // 授权窗内立即 createAsset（写入过程不受授权时限约束）
      assetUri = await helper.createAsset(
        isImage ? photoAccessHelper.PhotoType.IMAGE : photoAccessHelper.PhotoType.VIDEO,
        ext, { title: title });
      const written: number =
        await MediaHelper.writeFileToUri(filePath, assetUri, context.filesDir);
      if (written < 0) {
        logWarn(`[r894] savebutton write failed: ${fileName}`);
        await MediaHelper.deleteGalleryAssetQuiet(context, assetUri);
        return '';
      }
      MediaHelper.recordGalleryCopy(context, filePath, assetUri);
      logInfo(`[r894] savebutton saved to gallery: ${fileName}（${written} 字节）`);
      return assetUri;
    } catch (e) {
      logWarn(`[r894] savebutton save failed: ${(e as Error).message}`);
      if (assetUri.length > 0) {
        await MediaHelper.deleteGalleryAssetQuiet(context, assetUri);
      }
      return '';
    }
  }

  /** 删一个残缺相册资产（best-effort） */
  private static async deleteGalleryAssetQuiet(context: common.UIAbilityContext,
    assetUri: string): Promise<void> {
    try {
      await photoAccessHelper.MediaAssetChangeRequest.deleteAssets(context, [assetUri]);
    } catch (e) {
      logWarn(`清理残缺相册资产失败: ${(e as Error).message}`);
    }
  }

  /** 相册写入权限是否已授予（纯同步查询，绝不弹窗、绝不抛异常） */
  static hasGalleryWritePermission(): boolean {
    try {
      const info = bundleManager.getBundleInfoForSelfSync(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
      const tokenId: number = info.appInfo.accessTokenId;
      if (tokenId <= 0) {
        return false;
      }
      const atm: abilityAccessCtrl.AtManager = abilityAccessCtrl.createAtManager();
      return atm.checkAccessTokenSync(tokenId, 'ohos.permission.WRITE_IMAGEVIDEO') ===
        abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;
    } catch (e) {
      return false;
    }
  }

  /** 把一份未登记的文件排进待补登队列（落盘，按 path 去重） */
  private static enqueuePendingGallery(filePath: string, fileName: string,
    kind: string): void {
    const ctx: common.UIAbilityContext | null = MediaHelper.galleryMapContext;
    if (ctx === null) {
      return;
    }
    try {
      const list: PendingGalleryItem[] = MediaHelper.loadPendingGallery();
      if (MediaHelper.pendingGallery === null) {
        return;
      }
      if (list.some((it: PendingGalleryItem): boolean => it.path === filePath)) {
        return;
      }
      const item: PendingGalleryItem = { path: filePath, name: fileName, kind: kind };
      list.push(item);
      MediaHelper.savePendingGallery();
      logInfo(`待补登相册入队: ${fileName}（当前 ${list.length} 项）`);
    } catch (e) {
      logWarn(`待补登相册入队失败: ${(e as Error).message}`);
    }
  }

  /** 从待补登队列移除一份（补登成功或文件已不存在时调用） */
  private static removePendingGallery(filePath: string): void {
    const ctx: common.UIAbilityContext | null = MediaHelper.galleryMapContext;
    if (ctx === null) {
      return;
    }
    try {
      const list: PendingGalleryItem[] = MediaHelper.loadPendingGallery();
      if (MediaHelper.pendingGallery === null) {
        return;
      }
      const next: PendingGalleryItem[] = list.filter(
        (it: PendingGalleryItem): boolean => it.path !== filePath);
      if (next.length === list.length) {
        return;
      }
      MediaHelper.pendingGallery = next;
      MediaHelper.savePendingGallery();
    } catch (e) {
      logWarn(`待补登相册出队失败: ${(e as Error).message}`);
    }
  }

  /**
   * 确保相册读写权限（r748）：都已授权直接 true；否则节流 5 分钟
   * 申请一次 READ+WRITE_IMAGEVIDEO，两项都批才算成功。
   */
  static async ensureGalleryPermissions(
    context: common.UIAbilityContext): Promise<boolean> {
    MediaHelper.stashGalleryContext(context);
    let granted: boolean = false;
    try {
      const info = bundleManager.getBundleInfoForSelfSync(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
      const atm: abilityAccessCtrl.AtManager = abilityAccessCtrl.createAtManager();
      granted = atm.checkAccessTokenSync(info.appInfo.accessTokenId,
        'ohos.permission.READ_IMAGEVIDEO') ===
        abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED &&
        atm.checkAccessTokenSync(info.appInfo.accessTokenId,
          'ohos.permission.WRITE_IMAGEVIDEO') ===
          abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;
    } catch (e) {
      granted = false;
    }
    if (granted) {
      return true;
    }
    const now: number = Date.now();
    if (now - MediaHelper.lastGalleryPromptAt < 5 * 60 * 1000) {
      logInfo('[r748] 相册权限申请节流中，稍后重试');
      return false;
    }
    MediaHelper.lastGalleryPromptAt = now;
    try {
      const atm: abilityAccessCtrl.AtManager = abilityAccessCtrl.createAtManager();
      const res = await atm.requestPermissionsFromUser(context,
        ['ohos.permission.READ_IMAGEVIDEO', 'ohos.permission.WRITE_IMAGEVIDEO']);
      const ok: boolean = res.authResults.length >= 2 &&
        res.authResults[0] === 0 && res.authResults[1] === 0;
      logInfo(`[r748] 相册权限申请结果 granted=${ok} results=${res.authResults.join(',')}`);
      return ok;
    } catch (e) {
      logWarn(`[r748] 相册权限申请失败: ${(e as Error).message}`);
      return false;
    }
  }

  /** 回前台时批量补登。前台有 UI 上下文，可正常弹权限窗；带节流防骚扰。 */
  static async flushPendingGallery(context: common.UIAbilityContext): Promise<void> {
    MediaHelper.stashGalleryContext(context);
    const list: PendingGalleryItem[] = MediaHelper.loadPendingGallery();
    if (list.length === 0) {
      return;
    }
    if (!MediaHelper.hasGalleryWritePermission()) {
      const now: number = Date.now();
      if (now - MediaHelper.lastGalleryPromptAt < 5 * 60 * 1000) {
        return;
      }
      MediaHelper.lastGalleryPromptAt = now;
      try {
        const atm: abilityAccessCtrl.AtManager = abilityAccessCtrl.createAtManager();
        const wr = await atm.requestPermissionsFromUser(context,
          ['ohos.permission.WRITE_IMAGEVIDEO']);
        if (wr.authResults.length === 0 || wr.authResults[0] !== 0) {
          logInfo('回前台补登：相册权限未授权，保留队列，稍后可再试');
          return;
        }
      } catch (e) {
        logWarn(`回前台补登申请相册权限失败: ${(e as Error).message}`);
        return;
      }
    }
    for (const item of list.slice()) {
      if (MediaHelper.galleryDeletingPaths.has(item.path)) {
        continue;
      }
      let exists: boolean = false;
      try {
        exists = fs.accessSync(item.path);
      } catch (e) {
        logWarn(`回前台补登：文件状态未知保留队列: ${item.name} (${(e as Error).message})`);
        continue;
      }
      if (!exists) {
        MediaHelper.removePendingGallery(item.path);
        continue;
      }
      if (MediaHelper.isInPublicDownloadDir(item.path)) {
        // 成品只一份：正本已在公共 Download，不再补登复制，出队
        MediaHelper.removePendingGallery(item.path);
        logInfo(`回前台补登跳过（正本已在公共 Download，只一份）: ${item.name}`);
        continue;
      }
      try {
        if (item.kind === 'image') {
          await MediaHelper.registerImageInGallery(context, item.path, item.name);
        } else {
          await MediaHelper.registerVideoInGallery(context, item.path, item.name);
        }
        if (MediaHelper.hasGalleryCopy(item.path)) {
          MediaHelper.removePendingGallery(item.path);
          logInfo(`回前台补登相册成功: ${item.name}`);
        }
      } catch (e) {
        logWarn(`回前台补登相册失败，保留队列: ${item.name} (${(e as Error).message})`);
      }
    }
  }

  // ---------------- 相册副本映射与同步删除 ----------------
  // 登记进相册的是拷进媒体库的另一份文件：删任务时同步删副本。
  // 映射值带源文件指纹（uri|size|mtime，认领资产 |adopted 不连删）；
  // JSON 原子保存；读坏隔离到 .corrupt- 时间戳且不缓存空表覆盖
  // （审查 715：无上下文/读失败时绝不缓存空表，后续保存会抹掉原记录）。

  /** 最近一次登记/删除用过的 Ability 上下文（映射文件要落在它的 filesDir 里） */
  private static galleryMapContext: common.UIAbilityContext | null = null;
  /** 源路径 → 资产 URI|指纹 的映射（null = 还没成功加载） */
  private static galleryMap: Map<string, string> | null = null;
  private static readonly GALLERY_MAP_NAME: string = 'gallery-copies.json';
  private static readonly GALLERY_SYNC_NAME: string = 'gallery-sync.json';
  /** 同步删开关缓存（null = 还没成功读盘） */
  private static gallerySyncDelete: boolean | null = null;
  private static readonly PENDING_GALLERY_NAME: string = 'gallery-pending.json';
  private static pendingGallery: PendingGalleryItem[] | null = null;
  /** 上次弹相册权限申请的时刻（节流，拒绝后 5 分钟内不再弹） */
  private static lastGalleryPromptAt: number = 0;

  /** JSON 原子保存：写临时文件再 rename，失败清临时文件 */
  private static saveJsonAtomic(path: string, text: string): boolean {
    MediaHelper.exportSeq++;
    const tmpPath: string = `${path}.tmp-${Date.now()}-${MediaHelper.exportSeq}`;
    try {
      const file: fs.File = fs.openSync(tmpPath,
        fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try {
        writeTextFully(file.fd, text);
      } finally {
        fs.closeSync(file);
      }
      fs.renameSync(tmpPath, path);
      return true;
    } catch (e) {
      logWarn(`JSON原子保存失败: ${path}, ${(e as Error).message}`);
      try {
        if (fs.accessSync(tmpPath)) {
          fs.unlinkSync(tmpPath);
        }
      } catch (e2) {
        logWarn(`JSON临时文件清理失败: ${tmpPath}, ${(e2 as Error).message}`);
      }
      return false;
    }
  }

  /** 懒加载待补登队列（无上下文/读失败不缓存，损坏隔离） */
  private static loadPendingGallery(): PendingGalleryItem[] {
    if (MediaHelper.pendingGallery !== null) {
      return MediaHelper.pendingGallery;
    }
    const ctx: common.UIAbilityContext | null = MediaHelper.galleryMapContext;
    if (ctx === null) {
      return [];
    }
    const path: string = `${ctx.filesDir}/${MediaHelper.PENDING_GALLERY_NAME}`;
    let exists: boolean = false;
    try {
      exists = fs.accessSync(path);
    } catch (e) {
      logWarn(`待补登队列存在性检查失败，不缓存: ${(e as Error).message}`);
      return [];
    }
    if (!exists) {
      const empty: PendingGalleryItem[] = [];
      MediaHelper.pendingGallery = empty;
      return empty;
    }
    try {
      const stat: fs.Stat = fs.statSync(path);
      if (!stat.isFile() || stat.size <= 0) {
        throw new Error('待补登队列不是有效的非空文件');
      }
      const file: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY);
      let text: string = '';
      try {
        const buf: ArrayBuffer = new ArrayBuffer(stat.size);
        readFullyExact(file.fd, buf, stat.size, 0);
        text = new util.TextDecoder().decodeToString(new Uint8Array(buf));
      } finally {
        fs.closeSync(file);
      }
      const parsed: Object = JSON.parse(text) as Object;
      if (!Array.isArray(parsed)) {
        throw new Error('待补登队列JSON根节点不是数组');
      }
      const list: PendingGalleryItem[] = [];
      for (const it of parsed as PendingGalleryItem[]) {
        if (it && typeof it.path === 'string' && typeof it.name === 'string' &&
          typeof it.kind === 'string' && it.path.length > 0 && it.name.length > 0) {
          list.push(it);
        }
      }
      MediaHelper.pendingGallery = list;
      return list;
    } catch (e) {
      const msg: string = (e as Error).message;
      const corruptPath: string = `${path}.corrupt-${Date.now()}`;
      try {
        fs.renameSync(path, corruptPath);
        const empty: PendingGalleryItem[] = [];
        MediaHelper.pendingGallery = empty;
        logWarn(`待补登队列读取失败，已隔离至 ${corruptPath}: ${msg}`);
        return empty;
      } catch (e2) {
        logWarn(`待补登队列读取失败且隔离失败，不缓存: ${msg}; ${(e2 as Error).message}`);
        return [];
      }
    }
  }

  /** 待补登队列落盘（未成功加载时拒绝保存，保护原记录） */
  private static savePendingGallery(): void {
    const ctx: common.UIAbilityContext | null = MediaHelper.galleryMapContext;
    const list: PendingGalleryItem[] | null = MediaHelper.pendingGallery;
    if (list === null) {
      logWarn('待补登队列尚未成功加载，拒绝保存以保护原记录');
      return;
    }
    if (ctx === null) {
      return;
    }
    try {
      const path: string = `${ctx.filesDir}/${MediaHelper.PENDING_GALLERY_NAME}`;
      MediaHelper.saveJsonAtomic(path, JSON.stringify(list));
    } catch (e) {
      logWarn(`待补登队列保存失败: ${(e as Error).message}`);
    }
  }

  /** 读「同步删除相册副本」开关（默认 true；读失败不缓存） */
  static getGallerySyncDeleteEnabled(context?: common.UIAbilityContext): boolean {
    if (context) {
      MediaHelper.stashGalleryContext(context);
    }
    if (MediaHelper.gallerySyncDelete !== null) {
      return MediaHelper.gallerySyncDelete;
    }
    const ctx: common.UIAbilityContext | null = MediaHelper.galleryMapContext;
    if (ctx === null) {
      return true;
    }
    const path: string = `${ctx.filesDir}/${MediaHelper.GALLERY_SYNC_NAME}`;
    let exists: boolean = false;
    try {
      exists = fs.accessSync(path);
    } catch (e) {
      logWarn(`相册副本同步开关存在性检查失败，不缓存: ${(e as Error).message}`);
      return true;
    }
    if (!exists) {
      MediaHelper.gallerySyncDelete = true;
      return true;
    }
    try {
      const stat: fs.Stat = fs.statSync(path);
      if (!stat.isFile() || stat.size <= 0) {
        throw new Error('相册副本同步开关不是有效的非空文件');
      }
      const file: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY);
      let text: string = '';
      try {
        const buf: ArrayBuffer = new ArrayBuffer(stat.size);
        readFullyExact(file.fd, buf, stat.size, 0);
        text = new util.TextDecoder().decodeToString(new Uint8Array(buf));
      } finally {
        fs.closeSync(file);
      }
      const parsed: Object = JSON.parse(text) as Object;
      if (parsed === null || typeof parsed !== 'object' || Array.isArray(parsed)) {
        throw new Error('相册副本同步开关JSON格式无效');
      }
      const obj: Record<string, Object> = parsed as Record<string, Object>;
      if (typeof obj['syncDelete'] !== 'boolean') {
        throw new Error('相册副本同步开关JSON格式无效');
      }
      const enabled: boolean = obj['syncDelete'] as boolean;
      MediaHelper.gallerySyncDelete = enabled;
      return enabled;
    } catch (e) {
      const msg: string = (e as Error).message;
      const corruptPath: string = `${path}.corrupt-${Date.now()}`;
      try {
        fs.renameSync(path, corruptPath);
        MediaHelper.gallerySyncDelete = true;
        logWarn(`相册副本同步开关读取失败，已隔离至 ${corruptPath}: ${msg}`);
        return true;
      } catch (e2) {
        logWarn(`相册副本同步开关读取失败且隔离失败，不缓存: ${msg}; ` +
          `${(e2 as Error).message}`);
        return true;
      }
    }
  }

  /** 写「同步删除相册副本」开关（未成功加载时拒绝保存，保护原记录） */
  static setGallerySyncDeleteEnabled(enabled: boolean,
    context?: common.UIAbilityContext): void {
    if (context) {
      MediaHelper.stashGalleryContext(context);
    }
    const ctx: common.UIAbilityContext | null = MediaHelper.galleryMapContext;
    if (ctx === null) {
      logWarn('相册副本同步开关缺少上下文，拒绝保存');
      return;
    }
    if (MediaHelper.gallerySyncDelete === null) {
      MediaHelper.getGallerySyncDeleteEnabled(ctx);
    }
    if (MediaHelper.gallerySyncDelete === null) {
      logWarn('相册副本同步开关尚未成功加载，拒绝保存以保护原记录');
      return;
    }
    const obj: Record<string, boolean> = { 'syncDelete': enabled };
    const path: string = `${ctx.filesDir}/${MediaHelper.GALLERY_SYNC_NAME}`;
    if (MediaHelper.saveJsonAtomic(path, JSON.stringify(obj))) {
      MediaHelper.gallerySyncDelete = enabled;
    } else {
      logWarn(`相册副本同步开关保存失败: ${path}`);
    }
  }

  /** 记住一个可用的 Ability 上下文 */
  private static stashGalleryContext(context: common.UIAbilityContext): void {
    MediaHelper.galleryMapContext = context;
  }

  /** 懒加载映射（无上下文/读失败不缓存，损坏隔离） */
  private static loadGalleryMap(): Map<string, string> {
    if (MediaHelper.galleryMap !== null) {
      return MediaHelper.galleryMap;
    }
    const ctx: common.UIAbilityContext | null = MediaHelper.galleryMapContext;
    if (ctx === null) {
      return new Map<string, string>();
    }
    const path: string = `${ctx.filesDir}/${MediaHelper.GALLERY_MAP_NAME}`;
    let exists: boolean = false;
    try {
      exists = fs.accessSync(path);
    } catch (e) {
      logWarn(`相册副本映射存在性检查失败，不缓存: ${(e as Error).message}`);
      return new Map<string, string>();
    }
    if (!exists) {
      const empty: Map<string, string> = new Map<string, string>();
      MediaHelper.galleryMap = empty;
      return empty;
    }
    try {
      const stat: fs.Stat = fs.statSync(path);
      if (!stat.isFile() || stat.size <= 0) {
        throw new Error('相册副本映射不是有效的非空文件');
      }
      const file: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY);
      let text: string = '';
      try {
        const buf: ArrayBuffer = new ArrayBuffer(stat.size);
        readFullyExact(file.fd, buf, stat.size, 0);
        text = new util.TextDecoder().decodeToString(new Uint8Array(buf));
      } finally {
        fs.closeSync(file);
      }
      const parsed: Object = JSON.parse(text) as Object;
      if (parsed === null || typeof parsed !== 'object' || Array.isArray(parsed)) {
        throw new Error('相册副本映射JSON根节点不是对象');
      }
      const obj: Record<string, string> = parsed as Record<string, string>;
      const map: Map<string, string> = new Map<string, string>();
      for (const k of Object.keys(obj)) {
        const v: string = obj[k];
        if (typeof v === 'string' && v.length > 0) {
          map.set(k, v);
        }
      }
      MediaHelper.galleryMap = map;
      return map;
    } catch (e) {
      const msg: string = (e as Error).message;
      const corruptPath: string = `${path}.corrupt-${Date.now()}`;
      try {
        fs.renameSync(path, corruptPath);
        const empty: Map<string, string> = new Map<string, string>();
        MediaHelper.galleryMap = empty;
        logWarn(`相册副本映射读取失败，已隔离至 ${corruptPath}: ${msg}`);
        return empty;
      } catch (e2) {
        logWarn(`相册副本映射读取失败且隔离失败，不缓存: ${msg}; ${(e2 as Error).message}`);
        return new Map<string, string>();
      }
    }
  }

  /** 映射落盘（未成功加载时拒绝保存，保护原记录） */
  private static saveGalleryMap(): void {
    const ctx: common.UIAbilityContext | null = MediaHelper.galleryMapContext;
    const map: Map<string, string> | null = MediaHelper.galleryMap;
    if (map === null) {
      logWarn('相册副本映射尚未成功加载，拒绝保存以保护原记录');
      return;
    }
    if (ctx === null) {
      return;
    }
    try {
      const obj: Record<string, string> = {};
      map.forEach((v: string, k: string): void => {
        obj[k] = v;
      });
      const path: string = `${ctx.filesDir}/${MediaHelper.GALLERY_MAP_NAME}`;
      MediaHelper.saveJsonAtomic(path, JSON.stringify(obj));
    } catch (e) {
      logWarn(`相册副本映射保存失败: ${(e as Error).message}`);
    }
  }

  /** 登记成功后记一笔映射（带源文件指纹） */
  private static recordGalleryCopy(context: common.UIAbilityContext, sourcePath: string,
    assetUri: string): void {
    try {
      MediaHelper.stashGalleryContext(context);
      const map: Map<string, string> = MediaHelper.loadGalleryMap();
      if (MediaHelper.galleryMap === null) {
        return;
      }
      map.set(sourcePath, MediaHelper.galleryMapValue(sourcePath, assetUri));
      MediaHelper.saveGalleryMap();
    } catch (e) {
      logWarn(`相册副本映射记录失败: ${(e as Error).message}`);
    }
  }

  /**
   * r632：收敛后的隐藏播放兜底副本路径（filesDir/.playback_backup，
   * 文件页不列它，不造成重复观感）。
   */
  static playbackBackupPath(context: common.Context, fileName: string): string {
    return `${context.filesDir}/.playback_backup/${fileName}`;
  }

  /** r630：媒体库资产 URI → 媒体沙箱路径（file://media/ 前缀替换） */
  static mediaUriToSandboxPath(uri: string): string {
    const prefix: string = 'file://media/';
    if (uri.startsWith(prefix)) {
      return `/data/storage/el2/media/${uri.substring(prefix.length)}`;
    }
    return '';
  }

  /** 某源路径是否已登记过相册（只读映射） */
  static hasGalleryCopy(sourcePath: string): boolean {
    return MediaHelper.loadGalleryMap().has(sourcePath);
  }

  /**
   * 按大小+显示名在相册里查资产（映射丢失时认领/核对用）。
   * 查询失败返回 ok=false（未知，不删不重登）。
   */
  static async queryGalleryAssets(context: common.UIAbilityContext, size: number,
    fileName: string): Promise<GalleryAssetQuery> {
    MediaHelper.stashGalleryContext(context);
    try {
      const helper: photoAccessHelper.PhotoAccessHelper =
        photoAccessHelper.getPhotoAccessHelper(context);
      const predicates: dataSharePredicates.DataSharePredicates =
        new dataSharePredicates.DataSharePredicates();
      predicates.equalTo(photoAccessHelper.PhotoKeys.SIZE, size);
      const fetchResult: photoAccessHelper.FetchResult<photoAccessHelper.PhotoAsset> =
        await helper.getAssets({
          fetchColumns: [
            photoAccessHelper.PhotoKeys.URI,
            photoAccessHelper.PhotoKeys.DISPLAY_NAME,
            photoAccessHelper.PhotoKeys.SIZE
          ],
          predicates: predicates
        });
      const uris: string[] = [];
      try {
        const assets: Array<photoAccessHelper.PhotoAsset> =
          await fetchResult.getAllObjects();
        const dot: number = fileName.lastIndexOf('.');
        const rawTitle: string = dot > 0 ? fileName.substring(0, dot) : fileName;
        const sanitized: string =
          rawTitle.replace(/[.\\/\\\\:*?"'`<>|{}\[\]]/g, '_');
        const ext: string = dot > 0 ? fileName.substring(dot) : '';
        for (const asset of assets) {
          const displayName: string =
            `${asset.get(photoAccessHelper.PhotoKeys.DISPLAY_NAME)}`;
          if (displayName === fileName || displayName === `${sanitized}${ext}`) {
            uris.push(`${asset.get(photoAccessHelper.PhotoKeys.URI)}`);
          }
        }
      } finally {
        fetchResult.close();
      }
      return { ok: true, uris: uris };
    } catch (e) {
      logWarn(`相册资产查询失败（未知，不删不重登）: ${(e as Error).message}`);
      return { ok: false, uris: [] };
    }
  }

  /** 认领一个已存在的相册资产为副本映射（|adopted 标记：删任务不连删） */
  static adoptGalleryCopy(context: common.UIAbilityContext, sourcePath: string,
    assetUri: string): void {
    MediaHelper.stashGalleryContext(context);
    const map: Map<string, string> = MediaHelper.loadGalleryMap();
    if (MediaHelper.galleryMap === null) {
      return;
    }
    map.set(sourcePath, `${MediaHelper.galleryMapValue(sourcePath, assetUri)}|adopted`);
    MediaHelper.saveGalleryMap();
    logInfo(`相册映射已重建: ${sourcePath}`);
  }

  /** 待补登队列随源文件路径迁移（新路径已有条目则删旧条目去重） */
  private static remapPendingGallery(oldPath: string, newPath: string): void {
    if (MediaHelper.galleryMapContext === null) {
      return;
    }
    const list: PendingGalleryItem[] = MediaHelper.loadPendingGallery();
    if (MediaHelper.pendingGallery === null) {
      return;
    }
    const item: PendingGalleryItem | undefined =
      list.find((it: PendingGalleryItem): boolean => it.path === oldPath);
    if (!item) {
      return;
    }
    const slash: number = newPath.lastIndexOf('/');
    const newName: string = slash >= 0 ? newPath.substring(slash + 1) : newPath;
    if (list.some((it: PendingGalleryItem): boolean => it.path === newPath)) {
      MediaHelper.pendingGallery = list.filter(
        (it: PendingGalleryItem): boolean => it.path !== oldPath);
    } else {
      item.path = newPath;
      item.name = newName;
    }
    MediaHelper.savePendingGallery();
    logInfo(`待补登相册队列已随路径迁移: ${oldPath} -> ${newPath}`);
  }

  /**
   * 把「源路径 → 资产 URI」映射的键换成新路径（文件迁移后删任务仍能
   * 找到副本）；新路径已有不同资产时保留两条不覆盖。
   */
  static remapGalleryCopy(oldPath: string, newPath: string): void {
    try {
      if (oldPath.length === 0 || newPath.length === 0 || oldPath === newPath) {
        return;
      }
      MediaHelper.remapPendingGallery(oldPath, newPath);
      const map: Map<string, string> = MediaHelper.loadGalleryMap();
      const value: string = map.get(oldPath) ?? '';
      const uri: string = MediaHelper.galleryUriOf(value);
      if (uri.length === 0) {
        return;
      }
      const existingUri: string =
        MediaHelper.galleryUriOf(map.get(newPath) ?? '');
      if (existingUri.length > 0 && existingUri !== uri) {
        logWarn(`相册副本映射冲突，保留两条不覆盖: ${oldPath} -> ${newPath}`);
        return;
      }
      const adopted: boolean = value.endsWith('|adopted');
      map.delete(oldPath);
      map.set(newPath,
        MediaHelper.galleryMapValue(newPath, uri) + (adopted ? '|adopted' : ''));
      MediaHelper.saveGalleryMap();
      logInfo(`相册副本映射已切换: ${oldPath} -> ${newPath}`);
    } catch (e) {
      logWarn(`相册副本映射切换失败: ${(e as Error).message}`);
    }
  }

  /**
   * r730 存量相册副本清理：认领资产（|adopted）只摘映射不连删；
   * 正本还在且指纹有效的旧副本走同步删除；正本缺失/指纹不符保留。
   */
  static async cleanupLegacyGalleryCopies(
    context: common.UIAbilityContext): Promise<number> {
    MediaHelper.stashGalleryContext(context);
    const map: Map<string, string> = MediaHelper.loadGalleryMap();
    if (MediaHelper.galleryMap === null || map.size === 0) {
      return 0;
    }
    const paths: string[] = [];
    const adoptedKeys: string[] = [];
    map.forEach((value: string, key: string): void => {
      if (value.endsWith('|adopted')) {
        adoptedKeys.push(key);
        return;
      }
      let sourceOk: boolean = false;
      try {
        const stat: fs.Stat = fs.statSync(key);
        sourceOk = stat.isFile() && stat.size > 0;
      } catch (e) {
        sourceOk = false;
      }
      if (sourceOk && MediaHelper.validGalleryUri(key).length > 0) {
        paths.push(key);
      } else {
        logInfo(`r730 存量相册副本保留（正本缺失/指纹不符，不删）: ${key}`);
      }
    });
    for (const key of adoptedKeys) {
      map.delete(key);
    }
    if (adoptedKeys.length > 0) {
      MediaHelper.saveGalleryMap();
      logInfo(`r730 认领相册资产不连删，已摘映射: ${adoptedKeys.length} 条`);
    }
    if (paths.length === 0) {
      return 0;
    }
    const result: GalleryDeleteResult =
      await MediaHelper.deleteGalleryCopies(paths, context);
    logInfo(`r730 存量相册副本清理完成: 删除 ${result.removedCount} 个，` +
      `未删 ${result.failedPaths.length} 个（保留映射下次重试）`);
    return result.removedCount;
  }

  /**
   * 删任务时同步删相册副本：先标记 deleting 防登记相撞，等在途登记
   * 落定（最多 10 轮），摘待补登队列，再走 Inner 真删。
   * 开关口径由调用方查 getGallerySyncDeleteEnabled 后决定是否调用。
   */
  static async deleteGalleryCopies(paths: string[],
    context?: common.UIAbilityContext): Promise<GalleryDeleteResult> {
    if (!paths || paths.length === 0) {
      return { failedPaths: [], removedCount: 0 };
    }
    for (const p of paths) {
      MediaHelper.galleryDeletingPaths.set(p,
        (MediaHelper.galleryDeletingPaths.get(p) ?? 0) + 1);
    }
    try {
      for (let round: number = 0; round < 10; round++) {
        const inflight: Array<Promise<string | boolean>> = [];
        for (const p of paths) {
          const video: Promise<string | boolean> | undefined =
            MediaHelper.galleryInflight.get(`video:${p}`);
          if (video !== undefined) {
            inflight.push(video);
          }
          const image: Promise<string | boolean> | undefined =
            MediaHelper.galleryInflight.get(`image:${p}`);
          if (image !== undefined) {
            inflight.push(image);
          }
        }
        if (inflight.length === 0) {
          break;
        }
        for (const task of inflight) {
          try {
            await task;
          } catch (e) {
            // 登记失败不阻塞删除
          }
        }
        if (round === 9) {
          logWarn('删除相册副本失败: 登记任务迟迟未落定，保留待重试');
          return { failedPaths: paths.slice(), removedCount: 0 };
        }
      }
      for (const p of paths) {
        MediaHelper.removePendingGallery(p);
      }
      return await MediaHelper.deleteGalleryCopiesInner(paths, context);
    } finally {
      for (const p of paths) {
        const count: number = (MediaHelper.galleryDeletingPaths.get(p) ?? 1) - 1;
        if (count <= 0) {
          MediaHelper.galleryDeletingPaths.delete(p);
        } else {
          MediaHelper.galleryDeletingPaths.set(p, count);
        }
      }
    }
  }

  private static async deleteGalleryCopiesInner(paths: string[],
    context?: common.UIAbilityContext): Promise<GalleryDeleteResult> {
    try {
      if (!paths || paths.length === 0) {
        return { failedPaths: [], removedCount: 0 };
      }
      if (context) {
        MediaHelper.stashGalleryContext(context);
      }
      const ctx: common.UIAbilityContext | null = MediaHelper.galleryMapContext;
      if (ctx === null) {
        logWarn('删除相册副本失败: 无可用上下文，映射未处理');
        return { failedPaths: paths.slice(), removedCount: 0 };
      }
      const map: Map<string, string> = MediaHelper.loadGalleryMap();
      if (MediaHelper.galleryMap === null) {
        logWarn('删除相册副本失败: 映射加载未成功，保留待重试');
        return { failedPaths: paths.slice(), removedCount: 0 };
      }
      const hitPaths: string[] = [];
      const hitUris: string[] = [];
      for (const p of paths) {
        const value: string = map.get(p) ?? '';
        if (!MediaHelper.canHaveGalleryCopy(p)) {
          // r830：非视频/图片不可能有相册副本；同路径残留映射是旧文件
          // 的，摘掉不连删，绝不为安装包等弹系统删图片/视频确认
          if (value.length > 0) {
            MediaHelper.pruneGalleryMapEntry(p, '非媒体文件残留映射');
          }
          continue;
        }
        if (value.endsWith('|adopted')) {
          // 认领资产不是本应用建的副本：只摘映射，不连删
          map.delete(p);
          MediaHelper.saveGalleryMap();
          continue;
        }
        const uri: string = MediaHelper.galleryUriOf(value);
        if (uri.length > 0) {
          // r830：指纹大小与现文件不符 = 路径已被新文件占用，映射属于
          // 旧文件，摘掉不连删（防删错资产、防无谓系统确认弹窗）
          const parts: string[] = value.split('|');
          if (parts.length >= 3 && parts[1].length > 0) {
            try {
              const stat: fs.Stat = fs.statSync(p);
              if (stat.isFile() && Number(parts[1]) !== stat.size) {
                MediaHelper.pruneGalleryMapEntry(p, '删除时源文件大小不符');
                continue;
              }
            } catch (e) {
              // 源文件已不在：副本仍应同步删，不因核验失败放弃
            }
          }
          hitPaths.push(p);
          hitUris.push(uri);
        }
      }
      if (hitUris.length === 0) {
        return { failedPaths: [], removedCount: 0 };
      }
      try {
        const atm: abilityAccessCtrl.AtManager = abilityAccessCtrl.createAtManager();
        const res = await atm.requestPermissionsFromUser(ctx,
          ['ohos.permission.WRITE_IMAGEVIDEO']);
        if (res.authResults.length === 0 || res.authResults[0] !== 0) {
          logWarn('删除相册副本失败: 相册写入权限未授权');
          return { failedPaths: hitPaths.slice(), removedCount: 0 };
        }
      } catch (e) {
        logWarn(`删除相册副本失败: 申请权限出错 ${(e as Error).message}`);
        return { failedPaths: hitPaths.slice(), removedCount: 0 };
      }
      const removedUris: Set<string> = new Set<string>();
      const failedPaths: string[] = [];
      let failed: number = 0;
      for (let start: number = 0; start < hitUris.length; start += 300) {
        const chunkUris: string[] = hitUris.slice(start, start + 300);
        const chunkPaths: string[] = hitPaths.slice(start, start + 300);
        try {
          await photoAccessHelper.MediaAssetChangeRequest.deleteAssets(ctx, chunkUris);
          for (const uri of chunkUris) {
            removedUris.add(uri);
          }
        } catch (e) {
          const err: BusinessError = e as BusinessError;
          const msg: string = (err.message ?? '').toLowerCase();
          if (err.code === 14000002 || msg.indexOf('cancel') >= 0) {
            // 资产已不存在或用户取消系统确认：整批不逐项重试，保留映射
            logWarn(`批量删除相册副本失败（不逐项重试）: code=${err.code} ${err.message}`);
            for (const p of chunkPaths) {
              failed++;
              failedPaths.push(p);
            }
            continue;
          }
          for (let i: number = 0; i < chunkUris.length; i++) {
            try {
              await photoAccessHelper.MediaAssetChangeRequest.deleteAssets(
                ctx, [chunkUris[i]]);
              removedUris.add(chunkUris[i]);
            } catch (e2) {
              if ((e2 as BusinessError).code === 14000002) {
                removedUris.add(chunkUris[i]);
              } else {
                failed++;
                failedPaths.push(chunkPaths[i]);
              }
            }
          }
        }
      }
      if (removedUris.size > 0) {
        const staleKeys: string[] = [];
        map.forEach((value: string, key: string): void => {
          if (removedUris.has(MediaHelper.galleryUriOf(value))) {
            staleKeys.push(key);
          }
        });
        for (const key of staleKeys) {
          map.delete(key);
        }
        MediaHelper.saveGalleryMap();
        logInfo(`已同步删除相册副本: ${removedUris.size} 个`);
      }
      if (failed > 0) {
        logWarn(`删除相册副本失败: ${failed} 个未删掉`);
      }
      return { failedPaths: failedPaths, removedCount: removedUris.size };
    } catch (e) {
      logWarn(`删除相册副本失败: ${(e as Error).message}`);
      return { failedPaths: paths.slice(), removedCount: 0 };
    }
  }

  /** 导出文件到沙箱内的 files/Download（同名改名，不截断已有） */
  static exportToSandboxDir(context: Context, filePath: string, fileName: string): string {
    const sandboxDir: string = `${context.filesDir}/../files/Download`;
    if (!MediaHelper.ensureDirectory(sandboxDir)) {
      logWarn(`创建沙箱目录失败或路径不是目录: ${sandboxDir}`);
      return '';
    }
    const exportName: string = MediaHelper.uniqueExportName(fileName,
      (name: string): boolean => {
        const dest: string = `${sandboxDir}/${name}`;
        return MediaHelper.pathTaken(dest) && !MediaHelper.isSameFile(filePath, dest);
      });
    const dest: string = `${sandboxDir}/${exportName}`;
    try {
      if (MediaHelper.isSameFile(filePath, dest)) {
        if (!MediaHelper.isRegularFile(filePath)) {
          logWarn(`导出到沙箱目录失败：源文件不存在或不是普通文件: ${filePath}`);
          return '';
        }
        return dest;
      }
      fs.copyFileSync(filePath, dest);
      logInfo(`已导出到沙箱目录: ${dest}`);
      return dest;
    } catch (e) {
      logWarn(`导出失败: ${(e as Error).message}`);
      return '';
    }
  }

  /** 文件是否存在（看 accessSync 返回值，审查 959） */
  static fileExists(path: string): boolean {
    try {
      return fs.accessSync(path);
    } catch (e) {
      return false;
    }
  }

  /**
   * 清理临时文件，返回清理数。残余 979 口径：只清本应用登记过的
   * 临时文件与应用专属命名（.hls_/.dash_ spool、.onedm-export-/
   * .onedm-backup- 残留），且须超过 24 小时；_resume_ 可恢复断点
   * 文件与正在导出/登记的目标一律不碰，绝不按扩展名扫公共 Download。
   */
  static cleanTempFiles(context: Context): number {
    const dir: string = MediaHelper.downloadDir(context);
    if (dir.length === 0) {
      return 0;
    }
    const prefixes: string[] = [
      '.hls_spool_', '.hls_sniff_', '.hls_seg_', '.hls_utls_seg_',
      '.hls_aria2_seg_', '.hls_init_', '.hls_aria2_init_', '.hls_key_',
      '.hls_aria2_key_', '.hls_playlist_', '.hls_utls_playlist_',
      '.hls_aria2_playlist_', '.hls_audio_', '.dash_'
    ];
    const nowSec: number = Date.now() / 1000;
    const maxAgeSec: number = 24 * 60 * 60;
    let cleaned: number = 0;
    try {
      const names: string[] = fs.listFileSync(dir);
      for (const name of names) {
        const path: string = `${dir}/${name}`;
        const normalized: string = MediaHelper.normalizePath(path);
        if (MediaHelper.reservedExportPaths.has(normalized) ||
          MediaHelper.registeredTempPaths.has(normalized)) {
          continue;
        }
        if (name.includes('_resume_')) {
          continue;
        }
        let appOwned: boolean = name.includes('.onedm-export-') ||
          name.includes('.onedm-backup-');
        if (!appOwned) {
          for (const prefix of prefixes) {
            if (name.startsWith(prefix)) {
              appOwned = true;
              break;
            }
          }
        }
        if (!appOwned) {
          continue;
        }
        try {
          const stat: fs.Stat = fs.statSync(path);
          if (!stat.isFile()) {
            continue;
          }
          if (!Number.isFinite(stat.mtime) || stat.mtime <= 0 ||
            nowSec - stat.mtime <= maxAgeSec) {
            continue;
          }
          fs.unlinkSync(path);
          cleaned++;
        } catch (e) {
          logWarn(`临时文件检查或清理失败，已跳过: ${path}, ${(e as Error).message}`);
        }
      }
    } catch (e) {
      logWarn(`清理临时文件失败: ${(e as Error).message}`);
    }
    logInfo(`临时文件清理完成: ${cleaned} 个`);
    return cleaned;
  }

  /** 取下载目录总大小（字节，递归子目录） */
  static downloadDirSize(context: Context): number {
    const dir: string = MediaHelper.downloadDir(context);
    if (dir.length === 0) {
      return 0;
    }
    return MediaHelper.dirSizeRecursive(dir, 0);
  }

  private static dirSizeRecursive(dir: string, depth: number): number {
    if (depth > 8) {
      return 0;
    }
    let names: string[] = [];
    try {
      names = fs.listFileSync(dir);
    } catch (e) {
      return 0;
    }
    let total: number = 0;
    for (const name of names) {
      const path: string = `${dir}/${name}`;
      try {
        const stat: fs.Stat = fs.statSync(path);
        if (stat.isDirectory()) {
          total += MediaHelper.dirSizeRecursive(path, depth + 1);
        } else if (stat.isFile()) {
          total += stat.size;
        }
      } catch (e) {
        // 忽略单个文件
      }
    }
    return total;
  }

  /** 下载目录路径：系统“下载”公共目录本身，未确立/不可用返回 '' */
  static downloadDir(context: Context): string {
    const pub: string = PublicDownloadDir.resolveDir();
    if (pub.length === 0) {
      logInfo('系统下载目录尚未确立（启动期正常，入队下载时自动确立）');
      return '';
    }
    if (!MediaHelper.ensureDirectory(pub)) {
      logWarn(`公共下载目录不可用（创建失败或不是目录）: ${pub}`);
      return '';
    }
    return pub;
  }

  /** 应用专属下载目录（沙箱 filesDir/downloads，保底用；不可用换备用目录） */
  static sandboxDownloadDir(context: Context): string {
    const dir: string = `${context.filesDir}/downloads`;
    if (MediaHelper.ensureDirectory(dir)) {
      return dir;
    }
    const alt: string = `${context.filesDir}/downloads_alt`;
    logWarn(`沙箱下载目录不可用，改用备用目录: ${dir} -> ${alt}`);
    if (MediaHelper.ensureDirectory(alt)) {
      return alt;
    }
    return context.filesDir;
  }

  /** 下载实际用的目录：公共目录可用就用它，否则落沙箱保底 */
  static downloadDirForDownload(context: Context): string {
    const pub: string = PublicDownloadDir.resolveDir();
    if (pub.length > 0 && MediaHelper.ensureDirectory(pub)) {
      return pub;
    }
    if (pub.length > 0) {
      logWarn(`公共下载目录不可用，下载改落沙箱: ${pub}`);
    }
    return MediaHelper.sandboxDownloadDir(context);
  }

  /** 写文本文件到沙箱下载目录，返回完整路径（先写临时文件再导出的流程用） */
  static writeTextFileToSandbox(context: Context, fileName: string,
    content: string): string {
    const dir: string = MediaHelper.sandboxDownloadDir(context);
    const path: string = `${dir}/${fileName}`;
    const file: fs.File = fs.openSync(path,
      fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    try {
      writeTextFully(file.fd, content);
    } finally {
      fs.closeSync(file);
    }
    logInfo(`已写文本文件（沙箱）: ${path}`);
    return path;
  }

  /** 写文本文件到下载目录，返回完整路径；下载目录未确立时抛错 */
  static writeTextFile(context: Context, fileName: string, content: string): string {
    const dir: string = MediaHelper.downloadDir(context);
    if (dir.length === 0) {
      throw new Error('系统下载目录未确立，无法保存文件');
    }
    const path: string = `${dir}/${fileName}`;
    const file: fs.File = fs.openSync(path,
      fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    try {
      writeTextFully(file.fd, content);
    } finally {
      fs.closeSync(file);
    }
    logInfo(`已写文本文件: ${path}`);
    return path;
  }

  /** 从下载目录读文本文件（不存在返回空串） */
  static readTextFile(context: Context, fileName: string): string {
    const dir: string = MediaHelper.downloadDir(context);
    if (dir.length === 0) {
      return '';
    }
    const path: string = `${dir}/${fileName}`;
    try {
      const stat: fs.Stat = fs.statSync(path);
      const file: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY);
      try {
        const buf: ArrayBuffer = new ArrayBuffer(stat.size);
        readFullyExact(file.fd, buf, stat.size, 0);
        return new util.TextDecoder().decodeToString(new Uint8Array(buf));
      } finally {
        fs.closeSync(file);
      }
    } catch (e) {
      return '';
    }
  }

  /**
   * 用系统应用打开一个文件（对应原 1DM 的“打开文件”：按类型选默认应用）。
   * r164：不再退到沙箱副本——沙箱是 OneDM 私有的，系统播放器读不到，退过去也是
   * 报“格式不支持或文件受损”。先导到公共目录（r173：exportToPublicDir 内部做
   * DEFAULT 模式 save（预置下载目录+文件名）拿系统签发的文件 URI 再写，写失败
   * 重取一次再试）；仍失败返回 false，由调用方弹人话提示。用户在保存界面取消
   * 过就不再弹选择器。鸿蒙没有 APK 安装，打开 APK 时会提示
   * 用包管理类应用打开（或直接提示无法打开）。
   * r174：点“打开”先按文件名查公共目录（findPublicCopy）——任务存的路径多半
   * 在沙箱（下载时公共目录未确立走了 r167 保底），而文件早已导出到公共目录；
   * 旧版只看任务路径是否在公共目录下，新启动后 resolveDir() 又是空的，于是
   * 每次都以为不在、又弹一次保存选择器，还撞上“已有同名文件，是否替换？”。
   * 查到已存在（大小 > 0）就直接打开播放，不调 exportToPublicDir、不弹选择器；
   * 只有确实不在公共目录时才走 r173 的 DEFAULT 模式 save 导出。
   */
  static async openFile(context: common.UIAbilityContext, filePath: string, fileName: string): Promise<boolean> {
    // r193：先确立公共目录再认路径——新启动后 resolveDir() 是空的（r170 起不再持久化），
    // 旧版直接拿空串比对，任务路径明明在公共目录里也认不出来，于是每次都走导出、弹保存选择器。
    // 确立后再比：任务路径在公共目录下（可能在 downloads/ 等子文件夹里，M-41 会按链接路径建子文件夹），
    // 且文件确实存在，就直接打开，不用再导出一份。
    let pubDir: string = PublicDownloadDir.resolveDir();
    if (pubDir.length === 0) {
      pubDir = await PublicDownloadDir.ensurePublicDirPath(context);
    }
    if (pubDir.length > 0 && filePath.startsWith(pubDir + '/')) {
      if (MediaHelper.fileExists(filePath)) {
        return await MediaHelper.openPublicFile(context, filePath, fileName);
      }
    }
    // r174：先按文件名查公共目录（之前导出过就直接播，不再弹保存选择器）。
    // r175：查到后先比大小——副本大小与源文件不一致就是写坏了/写了一半的残留，
    // 不能直接打开（播放器会报格式不支持/文件受损），当作不存在走下面重新导出。
    const existing: string = await MediaHelper.findPublicCopy(context, fileName);
    if (existing.length > 0) {
      if (MediaHelper.isPublicCopyComplete(existing, filePath)) {
        return await MediaHelper.openPublicFile(context, existing, fileName);
      }
      logWarn(`公共目录副本不完整，重新导出: ${fileName}`);
    }
    const res: PublicExportResult = await MediaHelper.exportToPublicDir(context, filePath, fileName);
    if (res.path.length === 0) {
      // r173：用户刚在保存界面取消过就不再弹选择器，直接返回 false。
      if (res.cancelled) {
        return false;
      }
      // r167：公共目录走不通时改用保存选择器（用户选位置存过去），再打开存好的文件；
      // 不再退到沙箱副本（系统播放器读不到沙箱）。保存失败或用户取消返回 false。
      const savedUri: string = await MediaHelper.exportViaSavePicker(context, filePath, fileName);
      if (savedUri.length === 0) {
        return false;
      }
      // r177：保存选择器返回的就是签发的文档 URI（file://docs/...），直接用它
      // 打开，不再转路径再拼回去（转路径会丢掉 docs authority，系统就不认了）。
      return await MediaHelper.openPublicFileByUri(context, savedUri, fileName);
    }
    // r177：导出刚拿到的就是选择器签发的原始文档 URI，优先直接用它打开；
    // 平板分支没有签发 URI（uri 为空）时才按路径走 toDocumentUri。
    if (res.uri.length > 0) {
      return await MediaHelper.openPublicFileByUri(context, res.uri, fileName);
    }
    return await MediaHelper.openPublicFile(context, res.path, fileName);
  }

  /**
   * 在公共下载目录里按文件名找已存在的文件（之前导出过），返回完整路径；
   * 找不到返回 ''。不弹任何 UI，只做 fs.stat。
   * r174：点“打开”弹保存选择器的根因——任务路径在沙箱，旧版只看任务路径
   * 是否在公共目录下，从不按文件名查。查两处：① PublicDownloadDir 给出的
   * 目录（DOWNLOAD 模式 URI 转来的原始路径，r170 日志证实是
   * Download/com.example.onedm.lite）；② 同级以应用名命名的文件夹
   * Download/OneDM（2026-11-23 16:20 截图里保存界面显示的目标文件夹就叫
   * OneDM）。华为官方文档说 DOWNLOAD 模式创建的是“以当前 HAP 包名命名的文件
   * 夹”，原始路径也证实是包名；但保存界面显示的是应用名，两者是否同一文件
   * 夹、还是盘上有两个文件夹，云端无法实证——所以两处都查，只认大小 > 0
   * 的文件（0 字节残片不算）。
   */
  static async findPublicCopy(context: common.UIAbilityContext, fileName: string): Promise<string> {
    let pubDir: string = PublicDownloadDir.resolveDir();
    if (pubDir.length === 0) {
      // 新启动后缓存是空的（r170 起不再持久化）：DOWNLOAD 模式静默取一次
      // （无弹窗），只为拿到目录路径。
      pubDir = await PublicDownloadDir.ensurePublicDirPath(context);
    }
    if (pubDir.length === 0) {
      return '';
    }
    const candidates: Array<string> = [`${pubDir}/${fileName}`];
    // r193：保存选择器导出时用户常选进公共目录下的 downloads/ 子文件夹（20:17:36 的导出就落在这里），
    // 只查顶层会漏掉已在公共目录里的文件、又弹保存选择器；downloads/ 也查。
    const downloadsCand: string = `${pubDir}/downloads/${fileName}`;
    if (downloadsCand !== candidates[0]) {
      candidates.push(downloadsCand);
    }
    // 同级应用名文件夹（见上）：若与上面是同一文件夹，去重后只查一次。
    const slash: number = pubDir.lastIndexOf('/');
    if (slash > 0) {
      const sibling: string = `${pubDir.substring(0, slash)}/OneDM/${fileName}`;
      if (sibling !== candidates[0]) {
        candidates.push(sibling);
      }
    }
    for (const cand of candidates) {
      try {
        const stat: fs.Stat = fs.statSync(cand);
        if (stat.size > 0) {
          logInfo(`公共目录已有同名文件，直接打开: ${cand}`);
          return cand;
        }
      } catch (e) {
        // 不存在，继续查下一个
      }
    }
    return '';
  }

  /**
   * 用 viewData Want 打开一个已在公共目录里的文件。
   * r175：修“点打开后系统播放器报格式不支持或文件受损”——Want 带
   * FLAG_AUTH_READ_URI_PERMISSION（SDK @ohos.app.ability.wantConstant.d.ts：
   * “Temporarily grants the receiver read permission for the URI”，@since 9，
   * 手机上可用；只有 FLAG_AUTH_PERSISTABLE_URI_PERMISSION 才是 2in1/平板限定），
   * MIME 改成具体类型（video/mp4 等）。
   * r177：修“点打开后系统显示预览失败 / 该文件可能已移动或重命名”。r175 的
   * toFileUri 拼的是 file:///storage/...（空 authority），这不是合法的用户文
   * 件 URI——华为官方《User File URI》写明，文档 URI 的格式是
   * 'file://docs/storage/Users/currentUser/<relative_path>/test.txt'，选择器
   * 签发的就是这个形式；file:///storage/... 接收方解析不到文件，就报文件可能
   * 已移动或重命名。本版改走文档 URI（toDocumentUri），Want 仍带授权标志。
   * 注意这不是 r172 那种“目录 URI + 文件名拼子 URI”——那是把已签发的 URI 再
   * 拼接；这里是按官方文档给出的固定格式、由已知路径还原出与选择器签发的逐字
   * 节相同的规范 URI（同一文件的签发 URI 与还原结果一致）。FileUri.getUriFromPath
   * 只支持沙箱内路径（.d.ts 原文 "the path of file in app sandbox"），公共目录
   * 路径不能用它。
   * r176 的 isPublicCopyComplete（大小完全相等才算完整）与写循环修复保持不变。
   */
  static async openPublicFile(context: common.UIAbilityContext, publicPath: string, fileName: string): Promise<boolean> {
    return await MediaHelper.openPublicFileByUri(context, MediaHelper.toDocumentUri(publicPath), fileName);
  }

  /**
   * 用已有的文档 URI（选择器签发，file://docs/... 形式）直接打开文件。
   * r177：导出刚拿到的就是签发的原始 URI，直接用它打开最稳妥；转路径再拼回去
   * 会丢掉 docs authority，系统就不认了（r176 16:43 日志里四次打开用的都是
   * file:///storage/...，系统每次都报文件可能已移动或重命名）。
   * 临时授权说明：选择器 URI 的读写授权本会话有效、退出后失效，但 URI 字符串
   * 本身是文件的规范标识（由路径决定，跨启动不变）；打开时 Want 带
   * FLAG_AUTH_READ_URI_PERMISSION，接收方在那一刻就被授予读权限，所以跨启动
   * 打开同一文件仍可用。
   */
  static async openPublicFileByUri(context: common.UIAbilityContext, uri: string, fileName: string): Promise<boolean> {
    const type: string = MediaHelper.openTypeOf(fileName);
    logInfo(`打开文件: ${uri}（${type.length > 0 ? type : '按后缀匹配'}）`);
    try {
      if (type.length > 0) {
        await context.startAbility({
          action: 'ohos.want.action.viewData',
          uri: uri,
          type: type,
          flags: wantConstant.Flags.FLAG_AUTH_READ_URI_PERMISSION
        });
      } else {
        // 华为官方《拉起文件处理类应用》：type 不支持 */*，不传时系统按 uri
        // 后缀名匹配。认不出的扩展名不传 type，让系统按后缀找处理应用，
        // 不再传 */* 导致明明装了处理应用也弹「暂无可用打开方式」。
        await context.startAbility({
          action: 'ohos.want.action.viewData',
          uri: uri,
          flags: wantConstant.Flags.FLAG_AUTH_READ_URI_PERMISSION
        });
      }
      return true;
    } catch (e) {
      logWarn(`打开文件失败: ${(e as Error).message}`);
      return false;
    }
  }

  /**
   * 打开文件时 Want.type 用什么（华为官方推荐 UTD、兼容 MIME，不支持
   * 通配星号星号）。根因：.hap 无 MIME、旧 mimeOf 回退通配，系统匹配不到
   * 用户装的 hap 安装器（其 skill 声明的是 UTD openharmony.hap）。
   * 安装包类先给预置 UTD；已知 MIME 的照旧给具体 MIME；其余按扩展名查
   * 预置 UTD，查不到/只查到通用文件返回 ''（调用方不传 type 按后缀匹配）。
   */
  static openTypeOf(fileName: string): string {
    const lower: string = fileName.toLowerCase();
    if (lower.endsWith('.hap')) {
      return 'openharmony.hap';
    }
    if (lower.endsWith('.app')) {
      return 'openharmony.app';
    }
    if (lower.endsWith('.hsp')) {
      return 'openharmony.hsp';
    }
    if (lower.endsWith('.har')) {
      return 'openharmony.har';
    }
    if (lower.endsWith('.apk') || lower.endsWith('.apks') || lower.endsWith('.aab') ||
      lower.endsWith('.xapk') || lower.endsWith('.apkm')) {
      return 'com.android.apk';
    }
    const mime: string = MediaHelper.mimeOf(fileName);
    if (mime !== '*/*') {
      return mime;
    }
    const dot: number = lower.lastIndexOf('.');
    const ext: string = dot >= 0 ? lower.substring(dot + 1) : '';
    if (ext.length > 0) {
      try {
        const utd: string =
          uniformTypeDescriptor.getUniformDataTypeByFilenameExtension(ext);
        if (utd.length > 0 && utd !== uniformTypeDescriptor.UniformDataType.FILE) {
          return utd;
        }
      } catch (e) {
        // 查不到落到不传 type
      }
    }
    return '';
  }

  /**
   * 把公共目录原始路径转成系统认得的文档 URI（Document URI）：
   * 'file://docs/storage/Users/currentUser/<relative_path>/<文件名>'。
   * r177：见 openPublicFile 的注释。路径按段百分号编码，/ 保留（空格、#、?、&、
   * 中文等都编掉）；非 /storage/ 开头的路径（理论上不会传到这里）退回旧的
   * file:// 形式。
   */
  static toDocumentUri(path: string): string {
    const encoded: string = path.split('/').map((seg: string): string => encodeURIComponent(seg)).join('/');
    if (path.startsWith('/storage/')) {
      return `file://docs${encoded}`;
    }
    return `file://${encoded}`;
  }

  /** 路径转分享 URI：已是 URI 原样；沙箱路径走 getUriFromPath；其余文档 URI */
  static toShareUri(path: string): string {
    if (path.startsWith('file://')) {
      return path;
    }
    if (path.startsWith('/data/storage/')) {
      try {
        return fileUri.getUriFromPath(path);
      } catch (e) {
        logWarn(`分享URI转换失败: ${(e as Error).message}`);
      }
    }
    return MediaHelper.toDocumentUri(path);
  }

  /**
   * 分享 UTD 类型（r785 P2 改精确类型）：SDK 建议传精确 UTD 匹配最合适
   * 接收方，匹配按 UTD 归属树（general.mpeg-4 属 general.video 属
   * general.media；general.file 属 general.entity，与媒体分支不互通）。
   * 旧口径视频/音频一律 general.file，真机面板无微信——说明微信未声明
   * general.file（或未声明文件类），文件格式救不了；更早 general.video
   * 无微信时 uri/title 尚有 bug（标题 VIDEO、uri 未转换），结论不可靠。
   * 现按扩展名查精确 UTD：视频/音频走媒体分支（微信若声明 video/
   * audio/media 即出现且按媒体发送），图片 general.image，其余
   * general.file。若微信三类媒体与文件均未声明，任何合法 UTD 都不会
   * 出现，只能走微信内选文件/文件管理器分享（见复测说明）。
   */
  static shareUtdOfFileName(fileName: string): string {
    const dot: number = fileName.lastIndexOf('.');
    const ext: string = dot >= 0 ? fileName.substring(dot + 1).toLowerCase() : '';
    const image: string[] = ['jpg', 'jpeg', 'png', 'gif', 'webp', 'bmp', 'heic',
      'heif', 'avif'];
    if (image.indexOf(ext) >= 0) {
      return 'general.image';
    }
    const video: string[] = ['mp4', 'mov', 'm4v', 'webm', 'mkv', 'avi', 'flv',
      'ts', '3gp', 'mpeg', 'mpg', 'wmv'];
    const audio: string[] = ['mp3', 'm4a', 'aac', 'ogg', 'opus', 'wav', 'flac',
      'wma', 'amr'];
    if (video.indexOf(ext) >= 0 || audio.indexOf(ext) >= 0) {
      try {
        const utd: string =
          uniformTypeDescriptor.getUniformDataTypeByFilenameExtension('.' + ext);
        if (utd.length > 0 && utd !== uniformTypeDescriptor.UniformDataType.FILE) {
          logInfo(`分享UTD ext=${ext} utd=${utd}`);
          return utd;
        }
      } catch (e) {
        // 查不到落宽泛媒体类型
      }
      const fallback: string = video.indexOf(ext) >= 0 ? 'general.video' : 'general.audio';
      logInfo(`分享UTD ext=${ext} utd=${fallback} fallback`);
      return fallback;
    }
    logInfo(`分享UTD ext=${ext} utd=general.file`);
    return 'general.file';
  }

  /** 分享记录 label（单选模式类型标签，与 UTD 同口径） */
  static shareLabelOfFileName(fileName: string): string {
    const dot: number = fileName.lastIndexOf('.');
    const ext: string = dot >= 0 ? fileName.substring(dot + 1).toLowerCase() : '';
    if (['jpg', 'jpeg', 'png', 'gif', 'webp', 'bmp', 'heic', 'heif', 'avif'].indexOf(ext) >= 0) {
      return 'IMAGE';
    }
    if (['mp4', 'mov', 'm4v', 'webm', 'mkv', 'avi', 'flv', 'ts', '3gp', 'mpeg',
      'mpg', 'wmv'].indexOf(ext) >= 0) {
      return 'VIDEO';
    }
    if (['mp3', 'm4a', 'aac', 'ogg', 'opus', 'wav', 'flac', 'wma', 'amr'].indexOf(ext) >= 0) {
      return 'AUDIO';
    }
    return 'FILE';
  }

  /**
   * 公共目录副本是否完整：两边都是普通文件、大小相等且抽样内容一致
   * 才算副本；源文件不在/比对失败一律不算（重新导出，不打开坏文件）。
   */
  static isPublicCopyComplete(publicPath: string, srcPath: string): boolean {
    try {
      const pubStat: fs.Stat = fs.statSync(publicPath);
      let srcStat: fs.Stat;
      try {
        srcStat = fs.statSync(srcPath);
      } catch (e) {
        return false;
      }
      if (!pubStat.isFile() || !srcStat.isFile() || pubStat.size <= 0) {
        return false;
      }
      if (pubStat.size !== srcStat.size) {
        logWarn(`公共目录副本大小不一致: ${publicPath} ${pubStat.size} 字节 ≠ ` +
          `源文件 ${srcStat.size} 字节，重新导出`);
        return false;
      }
      if (!MediaHelper.sameContentSample(publicPath, srcPath, pubStat.size)) {
        logWarn(`公共目录同名文件内容与源文件不一致，不当副本打开: ${publicPath}`);
        return false;
      }
      return true;
    } catch (e) {
      return false;
    }
  }

  /** 抽样比对两文件内容：头/中/尾各 64KB（小文件整比） */
  private static sameContentSample(pathA: string, pathB: string, size: number): boolean {
    const SAMPLE: number = 64 * 1024;
    const offsets: number[] = [];
    if (size <= SAMPLE * 3) {
      offsets.push(0);
    } else {
      offsets.push(0);
      offsets.push(Math.floor((size - SAMPLE) / 2));
      offsets.push(size - SAMPLE);
    }
    const length: number = size <= SAMPLE * 3 ? size : SAMPLE;
    let fileA: fs.File | null = null;
    let fileB: fs.File | null = null;
    try {
      fileA = fs.openSync(pathA, fs.OpenMode.READ_ONLY);
      fileB = fs.openSync(pathB, fs.OpenMode.READ_ONLY);
      for (const offset of offsets) {
        const bufA: ArrayBuffer = new ArrayBuffer(length);
        const bufB: ArrayBuffer = new ArrayBuffer(length);
        readFullyExact(fileA.fd, bufA, length, offset);
        readFullyExact(fileB.fd, bufB, length, offset);
        const bytesA: Uint8Array = new Uint8Array(bufA);
        const bytesB: Uint8Array = new Uint8Array(bufB);
        for (let i: number = 0; i < length; i++) {
          if (bytesA[i] !== bytesB[i]) {
            return false;
          }
        }
      }
      return true;
    } catch (e) {
      logWarn(`公共目录副本内容比对失败: ${(e as Error).message}`);
      return false;
    } finally {
      if (fileA !== null) {
        try { fs.closeSync(fileA); } catch (e) { /* 忽略 */ }
      }
      if (fileB !== null) {
        try { fs.closeSync(fileB); } catch (e) { /* 忽略 */ }
      }
    }
  }

  /** 把选择器返回的 URI 转成原始路径；转不出来返回 '' */
  static fileUriToPath(uri: string): string {
    try {
      return new fileUri.FileUri(uri).path;
    } catch (e) {
      logWarn(`URI 转路径失败: ${(e as Error).message}`);
      return '';
    }
  }

  /**
   * 用系统“保存”选择器把文件存到用户选的位置。返回保存后的文件 URI；
   * 用户取消或失败返回 ''。写失败按目标原大小恢复/清理残片。
   */
  static async exportViaSavePicker(context: common.UIAbilityContext, filePath: string,
    fileName: string): Promise<string> {
    try {
      if (!MediaHelper.isRegularFile(filePath)) {
        logWarn(`保存选择器导出失败：源文件不存在或不是普通文件: ${filePath}`);
        return '';
      }
      const opts: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
      opts.newFileNames = [fileName];
      const vp: picker.DocumentViewPicker = new picker.DocumentViewPicker(context);
      const uris: Array<string> = await vp.save(opts);
      if (!uris || uris.length === 0) {
        logWarn('保存选择器：用户取消');
        return '';
      }
      const destUri: string = uris[0];
      const beforeSize: number = await MediaHelper.probeDestSize(destUri);
      const written: number =
        await MediaHelper.writeFileToUri(filePath, destUri, context.filesDir);
      if (written < 0) {
        await MediaHelper.cleanupFailedPickerExport(destUri, beforeSize);
        logWarn(`保存选择器导出失败：文件写入或收尾失败: ${destUri}`);
        return '';
      }
      logInfo(`保存选择器导出成功: ${destUri}，已写 ${written} 字节`);
      return destUri;
    } catch (e) {
      logWarn(`保存选择器导出失败: ${(e as Error).message}`);
      return '';
    }
  }

  /**
   * 多选另存：一次保存选择器选目录，newFileNames 一次登记全部文件名
   * （官方多文件保存），返回逐条成功与否（与入参同序）。用户取消全 false。
   * 同名先改名去重，避免选择器内互相覆盖。
   */
  static async exportManyViaSavePicker(context: common.UIAbilityContext,
    items: SavePickerItem[]): Promise<boolean[]> {
    const results: boolean[] = items.map((): boolean => false);
    const validIdx: number[] = [];
    const names: string[] = [];
    const used: Set<string> = new Set<string>();
    for (let i: number = 0; i < items.length; i++) {
      if (!MediaHelper.isRegularFile(items[i].filePath)) {
        logWarn(`多选另存跳过：源文件不存在或不是普通文件: ${items[i].filePath}`);
        continue;
      }
      const name: string = MediaHelper.uniqueExportName(items[i].fileName,
        (n: string): boolean => used.has(n));
      used.add(name);
      validIdx.push(i);
      names.push(name);
    }
    if (validIdx.length === 0) {
      return results;
    }
    try {
      const opts: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
      opts.newFileNames = names;
      const vp: picker.DocumentViewPicker = new picker.DocumentViewPicker(context);
      const uris: Array<string> = await vp.save(opts);
      if (!uris || uris.length === 0) {
        logWarn('多选另存：用户取消');
        return results;
      }
      logInfo(`多选另存：选择器返回 ${uris.length} 个 URI，待写 ${validIdx.length} 个`);
      for (let k: number = 0; k < validIdx.length; k++) {
        const i: number = validIdx[k];
        if (k >= uris.length || uris[k].length === 0) {
          logWarn(`多选另存失败：选择器未返回目标 URI: ${names[k]}`);
          continue;
        }
        const destUri: string = uris[k];
        const beforeSize: number = await MediaHelper.probeDestSize(destUri);
        const written: number = await MediaHelper.writeFileToUri(
          items[i].filePath, destUri, context.filesDir);
        if (written < 0) {
          await MediaHelper.cleanupFailedPickerExport(destUri, beforeSize);
          logWarn(`多选另存失败：写入失败 ${names[k]} -> ${destUri}`);
          continue;
        }
        results[i] = true;
        logInfo(`多选另存成功: ${names[k]} -> ${destUri}，已写 ${written} 字节`);
      }
    } catch (e) {
      logWarn(`多选另存失败: ${(e as Error).message}`);
    }
    return results;
  }

  /** 按扩展名猜 MIME 类型（音视频给具体类型，让播放器选对解封装器） */
  static mimeOf(fileName: string): string {
    const lower: string = fileName.toLowerCase();
    if (lower.endsWith('.mp4')) {
      return 'video/mp4';
    }
    if (lower.endsWith('.mkv')) {
      return 'video/x-matroska';
    }
    if (lower.endsWith('.webm')) {
      return 'video/webm';
    }
    if (lower.endsWith('.ts') || lower.endsWith('.m2ts')) {
      return 'video/mp2t';
    }
    if (lower.endsWith('.mov')) {
      return 'video/quicktime';
    }
    if (lower.endsWith('.mp3')) {
      return 'audio/mpeg';
    }
    if (lower.endsWith('.m4a')) {
      return 'audio/mp4';
    }
    if (lower.endsWith('.flac')) {
      return 'audio/flac';
    }
    if (lower.endsWith('.wav')) {
      return 'audio/wav';
    }
    if (lower.endsWith('.aac')) {
      return 'audio/aac';
    }
    if (lower.endsWith('.ogg') || lower.endsWith('.oga') || lower.endsWith('.opus')) {
      return 'audio/ogg';
    }
    if (lower.endsWith('.weba')) {
      return 'audio/webm';
    }
    if (lower.endsWith('.wma')) {
      return 'audio/x-ms-wma';
    }
    if (lower.endsWith('.amr')) {
      return 'audio/amr';
    }
    if (lower.endsWith('.m4b')) {
      return 'audio/mp4';
    }
    if (lower.endsWith('.jpg') || lower.endsWith('.jpeg') || lower.endsWith('.png') ||
      lower.endsWith('.gif') || lower.endsWith('.webp')) {
      return 'image/*';
    }
    if (lower.endsWith('.pdf')) {
      return 'application/pdf';
    }
    if (lower.endsWith('.txt') || lower.endsWith('.srt') || lower.endsWith('.vtt') ||
      lower.endsWith('.log')) {
      return 'text/plain';
    }
    if (lower.endsWith('.html') || lower.endsWith('.htm')) {
      return 'text/html';
    }
    if (lower.endsWith('.zip')) {
      return 'application/zip';
    }
    if (lower.endsWith('.rar')) {
      return 'application/vnd.rar';
    }
    if (lower.endsWith('.7z')) {
      return 'application/x-7z-compressed';
    }
    if (lower.endsWith('.apk')) {
      return 'application/vnd.android.package-archive';
    }
    if (lower.endsWith('.tar')) {
      return 'application/x-tar';
    }
    if (lower.endsWith('.gz') || lower.endsWith('.tgz')) {
      return 'application/gzip';
    }
    if (lower.endsWith('.bz2')) {
      return 'application/x-bzip2';
    }
    if (lower.endsWith('.xz')) {
      return 'application/x-xz';
    }
    if (lower.endsWith('.doc')) {
      return 'application/msword';
    }
    if (lower.endsWith('.docx')) {
      return 'application/vnd.openxmlformats-officedocument.wordprocessingml.document';
    }
    if (lower.endsWith('.xls')) {
      return 'application/vnd.ms-excel';
    }
    if (lower.endsWith('.xlsx')) {
      return 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet';
    }
    if (lower.endsWith('.ppt')) {
      return 'application/vnd.ms-powerpoint';
    }
    if (lower.endsWith('.pptx')) {
      return 'application/vnd.openxmlformats-officedocument.presentationml.presentation';
    }
    if (lower.endsWith('.epub')) {
      return 'application/epub+zip';
    }
    if (lower.endsWith('.csv')) {
      return 'text/csv';
    }
    if (lower.endsWith('.md')) {
      return 'text/markdown';
    }
    if (lower.endsWith('.json')) {
      return 'application/json';
    }
    if (lower.endsWith('.xml')) {
      return 'text/xml';
    }
    // .hap/.app/.hsp/.har 无 MIME（预置 UTD openharmony.*），打开走
    // openTypeOf 的 UTD；此处回退 */* 仅供 PreviewKit 判定，不进 Want.type。
    return '*/*';
  }

  /** 是否为视频文件（内置播放器分流用） */
  static isVideoFile(fileName: string): boolean {
    if (MediaHelper.mimeOf(fileName).startsWith('video/')) {
      return true;
    }
    const lower: string = fileName.toLowerCase();
    const exts: string[] = ['.ts', '.m2ts', '.mov', '.avi', '.flv', '.rmvb', '.vob',
      '.3gp', '.m4v', '.mpg', '.mpeg', '.wmv', '.asf'];
    for (const ext of exts) {
      if (lower.endsWith(ext)) {
        return true;
      }
    }
    return false;
  }

  /** 是否为音频文件（内置播放器分流用） */
  static isAudioFile(fileName: string): boolean {
    const lower: string = fileName.toLowerCase();
    const exts: string[] = ['.mp3', '.m4a', '.aac', '.flac', '.wav', '.ogg', '.opus',
      '.weba', '.wma', '.ape', '.mid', '.midi', '.amr', '.m4b', '.oga', '.aiff',
      '.aif', '.caf', '.ac3', '.dts', '.mka'];
    for (const ext of exts) {
      if (lower.endsWith(ext)) {
        return true;
      }
    }
    return false;
  }

  /**
   * 文件类型砖图标（任务卡/文件页/文件夹页共用，官方 HarmonyOS Symbol）。
   * 按扩展名全表判定；无扩展名时用 hint（任务类型：'audio'/'video'）
   * 或 url 路径扩展名兜底，仍认不出才回通用文档图标。
   */
  /** 是否安装包文件（文件页据此跳过系统问号图标，统一 install 符号） */
  static isInstallFile(fileName: string): boolean {
    const install: string[] = ['hap', 'app', 'hsp', 'har', 'apk', 'apks', 'aab', 'xapk',
      'apkm', 'ipa', 'exe', 'msi', 'dmg', 'pkg', 'deb', 'rpm', 'appimage'];
    return install.includes(MediaHelper.extOfName(fileName));
  }

  /**
   * r830：删除确认文案按文件类型——全同类才报类名（安装包/视频/图片/
   * 音频），混合或认不出报「文件」。多选删安装包不再出现图片/视频字样。
   */
  static deleteTypeLabel(names: string[]): string {
    if (names.length === 0) {
      return '文件';
    }
    let label: string = '';
    for (const name of names) {
      let cur: string = '文件';
      if (MediaHelper.isInstallFile(name)) {
        cur = '安装包';
      } else if (MediaHelper.isVideoFile(name)) {
        cur = '视频';
      } else if (MediaHelper.isImageFile(name) ||
        ['avif', 'heic', 'heif'].includes(MediaHelper.extOfName(name))) {
        cur = '图片';
      } else if (MediaHelper.isAudioFile(name)) {
        cur = '音频';
      }
      if (label.length === 0) {
        label = cur;
      } else if (label !== cur) {
        return '文件';
      }
    }
    return label;
  }

  /**
   * r830：只有视频/图片才可能有相册副本（登记入口只认 mp4 与图片，
   * 改名后的常见视频/图片扩展名一并放行）。安装包/压缩包/音频/文档等
   * 永不走 deleteAssets——否则残留映射会让系统弹「删除图片/视频」确认，
   * 用户多选删安装包却被问删图片视频（真机实证）。
   */
  private static canHaveGalleryCopy(path: string): boolean {
    const ext: string = MediaHelper.extOfName(path);
    const media: string[] = ['mp4', 'mkv', 'mov', 'webm', 'm4v', 'avi', 'ts',
      'm2ts', 'mts', 'wmv', 'flv', 'mpg', 'mpeg', '3gp', '3g2', 'rmvb', 'rm',
      'vob', 'asf', 'jpg', 'jpeg', 'png', 'webp', 'gif', 'avif', 'bmp',
      'heic', 'heif'];
    return media.includes(ext);
  }

  static fileTileIcon(fileName: string, hint: string = '', url: string = ''): Resource {
    let ext: string = MediaHelper.extOfName(fileName);
    if (ext.length === 0 && url.length > 0) {
      const path: string = url.split('?')[0].split('#')[0];
      ext = MediaHelper.extOfName(path.substring(path.lastIndexOf('/') + 1));
    }
    const audio: string[] = ['mp3', 'm4a', 'aac', 'flac', 'wav', 'ogg', 'oga', 'opus',
      'weba', 'wma', 'ape', 'mid', 'midi', 'amr', 'm4b', 'aiff', 'aif', 'caf', 'ac3',
      'dts', 'mka', 'alac', 'dsf', 'dff'];
    const video: string[] = ['mp4', 'mkv', 'mov', 'webm', 'm4v', 'ts', 'm2ts', 'mts',
      'avi', 'wmv', 'flv', 'mpg', 'mpeg', '3gp', '3g2', 'rmvb', 'rm', 'vob', 'asf',
      'm3u8', 'mpd'];
    const image: string[] = ['jpg', 'jpeg', 'png', 'gif', 'webp', 'bmp', 'svg', 'heic',
      'heif', 'avif', 'tif', 'tiff', 'ico'];
    const archive: string[] = ['zip', 'rar', '7z', 'tar', 'gz', 'tgz', 'bz2', 'xz',
      'zst', 'lz4', 'cab', 'arj', 'lzh', 'ace', 'zoo', 'cpio', 'rpm2', 'wim', 'swm', 'esd', 'dmg2', 'sit', 'sitx', 'hqx', 'uuf', 'xxe', 'par2', '001', 'z01'];
    const install: string[] = ['hap', 'app', 'hsp', 'har', 'apk', 'apks', 'aab', 'xapk',
      'apkm', 'ipa', 'exe', 'msi', 'dmg', 'pkg', 'deb', 'rpm', 'appimage'];
    const ebook: string[] = ['epub', 'mobi', 'azw', 'azw3', 'chm', 'fb2', 'lit', 'pdb', 'cbr', 'cbz', 'xps', 'oxps', 'djvu', 'djv', 'ps', 'eps'];
    const doc: string[] = ['doc', 'docx', 'rtf', 'odt', 'tex', 'pages', 'wps', 'et', 'dps', 'numbers2'];
    const txt: string[] = ['txt', 'md', 'log']; // r875 文本独立图标
    const sheet: string[] = ['xls', 'xlsx', 'csv', 'ods', 'numbers'];
    const slides: string[] = ['ppt', 'pptx', 'odp', 'key'];
    const code: string[] = ['js', 'ts', 'ets', 'java', 'kt', 'py', 'c', 'cpp', 'h',
      'hpp', 'cs', 'go', 'rs', 'swift', 'php', 'rb', 'sh', 'html', 'htm', 'css',
      'json', 'xml', 'yaml', 'yml', 'toml', 'ini', 'sql', 'cfg', 'conf', 'bat', 'cmd', 'ps1', 'lua', 'pl', 'r', 'scala', 'vue', 'tsx', 'jsx', 'scss', 'less'];
    const font: string[] = ['ttf', 'otf', 'woff', 'woff2'];
    const disk: string[] = ['iso', 'img', 'bin', 'cue', 'nrg'];
    if (audio.includes(ext) || (ext.length === 0 && hint === 'audio')) {
      return $r('app.media.file_audio');
    }
    if (video.includes(ext) || (ext.length === 0 && hint === 'video')) {
      return $r('app.media.file_video');
    }
    if (image.includes(ext)) {
      return $r('app.media.file_image');
    }
    if (archive.includes(ext)) {
      return $r('app.media.file_zip');
    }
    if (install.includes(ext)) {
      // 官方 install（应用包样式）；此前 square_and_arrow_down 像下载图标
      return $r('app.media.file_hap'); // r799 install真机渲染像倒拇指，改方框下箭头安装包
    }
    if (ebook.includes(ext)) {
      return $r('app.media.file_ebook');
    }
    if (txt.includes(ext)) {
      return $r('app.media.file_txt');
    }
    if (doc.includes(ext)) {
      return $r('app.media.file_doc');
    }
    if (ext === 'pdf') {
      return $r('app.media.file_pdf');
    }
    if (sheet.includes(ext)) {
      return $r('app.media.file_xls');
    }
    if (slides.includes(ext)) {
      return $r('app.media.file_ppt');
    }
    if (code.includes(ext)) {
      return $r('app.media.file_code');
    }
    if (font.includes(ext)) {
      return $r('app.media.file_font');
    }
    if (disk.includes(ext)) {
      return $r('app.media.file_disk');
    }
    if (ext === 'torrent') {
      return $r('app.media.file_torrent');
    }
    if (ext === 'srt' || ext === 'ass' || ext === 'vtt') {
      return $r('app.media.file_subtitle');
    }
    return $r('app.media.file_other'); // r875 其他文件
  }

  /** 文件名扩展名（小写不含点，无扩展名/隐藏文件返回 ''） */
  private static extOfName(fileName: string): string {
    const base: string = fileName.substring(fileName.lastIndexOf('/') + 1);
    const dot: number = base.lastIndexOf('.');
    return dot > 0 ? base.substring(dot + 1).toLowerCase() : '';
  }

  /** 是否为图片文件（内置图片查看器分流用） */
  static isImageFile(fileName: string): boolean {
    const lower: string = fileName.toLowerCase();
    const exts: string[] = ['.jpg', '.jpeg', '.png', '.webp', '.gif', '.bmp'];
    for (const ext of exts) {
      if (lower.endsWith(ext)) {
        return true;
      }
    }
    return false;
  }
}
