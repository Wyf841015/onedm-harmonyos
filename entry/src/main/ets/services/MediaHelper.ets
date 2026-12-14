/**
 * 媒体与文件助手（原创实现）
 * 对应原 1DM 的系统集成功能：媒体扫描（把下载好的音视频登记到系统媒体库）、
 * 临时文件清理、打开下载好的文件（鸿蒙没有 APK 安装，用系统应用打开文件代替）。
 * 鸿蒙应用沙箱内文件需先移到公共目录或用文件选择器导出，这里用“导出到公共下载目录”实现。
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
import { BusinessError } from '@ohos.base';
import { PublicDownloadDir } from './PublicDownloadDir';
import { logInfo, logWarn } from '../utils/Logger';

/**
 * exportToPublicDir 的返回：path 为导出后的原始路径（'' 表示未导出），
 * cancelled 表示用户是否在保存界面点了取消（调用方据此决定不要再弹选择器）。
 */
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

export class MediaHelper {
  /**
   * 导出一个已下载文件到公共下载目录（系统“下载”文件夹），返回导出后的路径。
   * 这样系统相册/文件管理器能看到它，相当于原 1DM 的媒体扫描效果。
   */
  /**
   * 导出文件到系统“下载”目录（文件管理器“下载”里直接可见）。
   * r173（按华为官方做法）：不要再对 URI 做拼接——r172 的“目录 URI + '/'
   * + 文件名拼文件 URI”不被官方保证，拼接后的 URI 默认未授权，正是
   * 13900001（Operation not permitted）的典型触发场景（用户贴的分析与官方
   * 文档核查结论一致）。正确流程：先用 DOWNLOAD 模式静默取 Download/<包名>/
   * 文件夹 URI（只当默认保存位置），再用 DEFAULT 模式 save 预置
   * defaultFilePathUri=文件夹 URI、newFileNames=[文件名]，拉起保存界面让用户
   * 确认，拿系统签发的文件 URI 再用 fs.open(URI) 异步分块写进去。
   * 写失败时重新取一次文件夹 URI、再 DEFAULT-save 一次，只重试一次；两次都
   * 失败返回 ''，调用方走兜底。用户在保存界面取消时直接返回 ''，不再重试、
   * 不再弹选择器。平板没有选择器 URI，走原始路径拷贝。
   * 不要静默回落到沙箱——沙箱里的文件管理器看不到，悄悄拷过去用户还是找不到
   * （3.1.15 的教训：旧版拷到沙箱 files/Download，用户在文件管理器里看不到）。
   */
  static async exportToPublicDir(context: common.UIAbilityContext, filePath: string, fileName: string): Promise<PublicExportResult> {
    // 手机：DEFAULT 模式 save 拿系统签发的文件 URI 再写（r173）。
    if (!PublicDownloadDir.isTabletSilent()) {
      return await MediaHelper.tryExportPreset(context, filePath, fileName);
    }
    // 平板：没有选择器 URI，走原始路径拷贝（真实权限；r171 的重试保留）。
    let dir: string = PublicDownloadDir.resolveDir();
    if (dir.length === 0) {
      dir = await PublicDownloadDir.ensurePublicDirPath(context);
      if (dir.length === 0) {
        logWarn('系统下载目录未确立，无法导出到公共目录');
        return { path: '', uri: '', cancelled: false };
      }
    }
    const first: string = MediaHelper.tryCopyToPublicDir(filePath, fileName, dir);
    if (first.length > 0) {
      return { path: first, uri: '', cancelled: false };
    }
    logWarn('导出到公共目录失败，重新取目录再试一次');
    const freshDir: string = await PublicDownloadDir.ensurePublicDirPath(context);
    if (freshDir.length === 0) {
      return { path: '', uri: '', cancelled: false };
    }
    return { path: MediaHelper.tryCopyToPublicDir(filePath, fileName, freshDir), uri: '', cancelled: false };
  }

  /** 往已确立的公共目录拷一个文件；成功返回目标路径，失败记 W 并返回 '' */
  private static tryCopyToPublicDir(filePath: string, fileName: string, publicDir: string): string {
    try {
      fs.mkdirSync(publicDir);
    } catch (e) {
      // 已存在
    }
    const dest: string = `${publicDir}/${fileName}`;
    try {
      fs.copyFileSync(filePath, dest);
      logInfo(`已导出到系统下载目录: ${dest}`);
      return dest;
    } catch (e) {
      logWarn(`导出失败: ${(e as Error).message}`);
      return '';
    }
  }

  /**
   * 手机导出：先 DOWNLOAD 模式静默取文件夹 URI（只当默认保存位置），再用
   * DEFAULT 模式 save 预置 defaultFilePathUri + newFileNames，拿系统签发的
   * 文件 URI 后 fs.open(URI) 异步分块写进去（r173）。成功返回 { path: 目标原始
   * 路径， uri: 选择器签发的原始文件 URI， cancelled: false }（调用方打开文件
   * 优先直接用 uri，见 r177）；失败返回 path ''；
   * 用户取消返回 { path: '', cancelled: true }，不再重试、不再弹选择器。
   * 写失败时重新取文件夹 URI、再 DEFAULT-save 一次，只重试一次。
   */
  /**
   * r196：按官方文档把 DOWNLOAD 模式文件夹 URI + 文件名转成原始路径。
   * 文件名那段先 encodeURIComponent（空格、中文、#、?、& 都编掉），再 new fileUri.FileUri(...).path
   * 还原出原始路径。转不出（URI 格式不对）返回 ''，调用方走保存选择器。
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

  private static async tryExportPreset(context: common.UIAbilityContext, filePath: string, fileName: string): Promise<PublicExportResult> {
    for (let attempt = 0; attempt < 2; attempt++) {
      const dirUri: string = await PublicDownloadDir.ensurePublicDirUri(context);
      if (dirUri.length === 0) {
        logWarn('系统下载目录未确立，无法导出到公共目录');
        if (attempt === 0) {
          logWarn('导出到公共目录失败，重新取目录再试一次');
          continue;
        }
        return { path: '', uri: '', cancelled: false };
      }
      // r196：按官方《Saving User Files》“Saving Files to the Download Directory”的写法，
      // 先试静默写——DOWNLOAD 模式文件夹 URI + 文件名，转原始路径后直接 fs.open 写，不弹保存选择器。
      // 关键是转成路径（new fileUri.FileUri(...).path）再 open，不要直接拿拼出来的 URI 去 open
      //（r172 就是直接拼 URI 用，报 13900001）。r195 诊断证实手机上可行，已扶正为常规路径；
      // 成了直接返回；不成再走下面的 DEFAULT 模式保存选择器。
      const silentPath: string = MediaHelper.trySilentExportPath(dirUri, fileName);
      if (silentPath.length > 0) {
        const silentWritten: number = await MediaHelper.writeFileToUri(filePath, silentPath);
        if (silentWritten >= 0) {
          logInfo(`静默导出成功：已写到系统下载目录: ${silentPath}，未弹保存选择器`);
          return { path: silentPath, uri: MediaHelper.toDocumentUri(silentPath), cancelled: false };
        }
        logWarn('静默导出失败：写公共目录不成，改走保存选择器');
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
      const written: number = await MediaHelper.writeFileToUri(filePath, destUri);
      if (written >= 0) {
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
   * 把源文件内容异步分块写进目标 URI，返回写好的字节数，失败返回 -1（并记 W）。
   * r169：必须用异步版 fs.open/read/write/close（await），同步版在主线程上拷
   * 大文件会堵住 UI、报 APP_FREEZE。目标 URI 必须是系统签发的（选择器返回的
   * 原始 URI），不要自己拼 URI——拼接后的 URI 默认未授权（r173）。
   * r176：修写循环失控（152 MB 导出后变成 10.19 GB）。根因：旧版每轮都传
   * { offset: 0 }——SDK（@ohos.file.fs.d.ts）规定 offset 是“当前 filePointer
   * 加 offset”的文件位置，带显式 offset 的读是定位读、不推进 filePointer，
   * 于是每轮都从 0 读同一块（第 1 MB），read 永远回 1 MB、永不到 0，
   * while (true) 永不结束，直到写满磁盘才报错；total !== srcSize 的校验在
   * 循环之后，根本没机会执行。本版按 HashUtil 的正确做法：offset 随 total
   * 递增（每轮读 total 处的一块），循环以 total < srcSize 为界；total 一超
   * 过源大小立即停下报失败，绝不继续写。
   */
  private static async writeFileToUri(filePath: string, destUri: string): Promise<number> {
    let srcFile: fs.File | null = null;
    let dstFile: fs.File | null = null;
    try {
      const srcSize: number = (await fs.stat(filePath)).size;
      // r218 防御：源和目标是同一个文件时直接返回已在原地，不要用 TRUNC 打开它——
      // 那会先把文件清成 0 字节再读，读到的就是空的（日志导出空白就是这么来的）。
      if (destUri === filePath) {
        return srcSize;
      }
      srcFile = await fs.open(filePath, fs.OpenMode.READ_ONLY);
      dstFile = await fs.open(destUri, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      const buf: ArrayBuffer = new ArrayBuffer(1024 * 1024);
      let total = 0;
      while (total < srcSize) {
        const toRead: number = Math.min(buf.byteLength, srcSize - total);
        const read: number = await fs.read(srcFile.fd, buf, { offset: total, length: toRead });
        if (read <= 0) {
          throw new Error(`读取源文件失败：未到文件尾就读不到数据（已读 ${total} 字节，源文件 ${srcSize} 字节）`);
        }
        let written = 0;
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
      return total;
    } catch (e) {
      logWarn(`导出失败: ${(e as Error).message}`);
      return -1;
    } finally {
      if (srcFile !== null) {
        try {
          await fs.close(srcFile);
        } catch (e) {
          // 忽略
        }
      }
      if (dstFile !== null) {
        try {
          await fs.close(dstFile);
        } catch (e) {
          // 忽略
        }
      }
    }
  }


  /**
   * r573：文件是否已在公共下载目录（系统媒体扫描会索引它，「所有视频」里
   * 能看到这一份）。2026-12-11 真机截图实证：公共目录正本 + createAsset
   * 相册副本同时被「所有视频」索引，每个视频成对出现、大小时长全同。
   * 双份的两个实际路径：① Download/com.example.onedm.lite/<文件名>
   * （下载落盘/自动移动的正本，任务 filePath 指向它）；② photoAccessHelper
   * .createAsset 在媒体库建的资产副本（registerVideo/ImageInGallery 拷入）。
   * SDK 无「登记已有文件触发扫描」API（photoAccessHelper 只有 createAsset
   * 建新资产），故单一正本口径：正本在公共目录时不再拷相册副本，靠系统
   * 扫描索引正本；正本还在沙箱（公共目录未确立/自动移动关）时系统扫不到，
   * 保留 createAsset 副本作为唯一可见份。存量双份不自动删（映射保留，
   * 删任务时同步删副本口径不变，用户也可在「所有视频」里手动删一份）。
   */
  private static isInPublicDownloadDir(filePath: string): boolean {
    const pub: string = PublicDownloadDir.resolveDir();
    if (pub.length > 0 && (filePath === pub || filePath.startsWith(pub + '/'))) {
      return true;
    }
    // resolveDir 未确立时按已知公共目录形状兜底判读
    return filePath.includes('/Download/com.example.onedm.lite/');
  }

  /** r598：登记前去重门——撤销 r573 的「公共目录跳过」，恢复相册可见性。
   *  r573 曾假设公共下载目录的正本会被系统媒体扫描索引、故跳过 createAsset；
   *  但真机反馈下载完成后相册里根本看不到视频/图片（系统并未可靠扫描该目录），
   *  这是 r573 引入的回归。改回「始终 createAsset 登记」，只保留「已登记过
   *  不重复建副本」这一层去重。代价：相册副本与公共目录正本可能成对出现，
   *  但「能看到」优先于「不重复」——存量重复用户可自行在相册删一份。 */
  private static shouldSkipGalleryCopy(filePath: string, fileName: string): boolean {
    if (MediaHelper.loadGalleryMap().has(filePath)) {
      logInfo(`相册登记跳过（已登记过，不重复建副本）: ${fileName}`);
      return true;
    }
    return false;
  }

  /**
   * r223：把下好的 mp4 视频登记进系统相册。
   * 只写到公共下载目录不够：相册读的是媒体库索引，应用用 fs 直接写盘不会触发
   * 媒体库登记，视频就一直在相册里看不见、只能去文件管理器翻。正确做法是
   * 用 photoAccessHelper.createAsset 在媒体库里建一个视频资产，再把文件内容
   * 拷进去，相册立刻就能看见。下载目录那份原文件不动（文件管理器、导出、
   * 打开都还指着它），相册里是另一份拷贝。
   * 需要 ohos.permission.WRITE_IMAGEVIDEO；没授权就记一条日志跳过，不阻塞下载收尾。
   */
  /**
   * r634：登记成功返回资产 URI（非空即成功），失败返回 ''。
   * 正本留在 App 私有沙箱（fs 可访问、播放器稳定），相册那份只是给系统相册看的副本。
   * 不再试图把媒体库物理路径（/data/storage/el2/media/...）当正本——华为媒体库是系统
   * 隔离的，第三方 App 根本无法用 fs 访问那个路径，那条收敛路走不通（r630/r632 死代码）。
   */
  static async registerVideoInGallery(context: common.UIAbilityContext,
    filePath: string, fileName: string): Promise<string> {
    // r332：先把上下文存下，删任务同步删相册副本时兜底用（见 deleteGalleryCopies）
    MediaHelper.stashGalleryContext(context);
    // 只登记 mp4 视频（.ts 相册不认，转码后才是 mp4）
    if (!fileName.toLowerCase().endsWith('.mp4')) {
      return '';
    }
    let exists: boolean = false;
    try {
      exists = fs.accessSync(filePath);
    } catch (e) {
      exists = false;
    }
    if (!exists) {
      return '';
    }
    // r573：已登记过就不重复建相册副本；返回已有资产 URI（非空=已登记）
    if (MediaHelper.shouldSkipGalleryCopy(filePath, fileName)) {
      return MediaHelper.loadGalleryMap().get(filePath) ?? '';
    }
    // r710：后台转码完成时应用往往在后台，鸿蒙禁止后台拉起授权弹窗——
    // requestPermissionsFromUser 会直接抛「Common inner error」，连窗口都不弹。
    // 改为先同步预检权限：已授权就照常登记（绝大多数用户，行为不变）；
    // 未授权则把这份文件排队，等回到前台有 UI 上下文时再申请+补登。
    if (!MediaHelper.hasGalleryWritePermission()) {
      MediaHelper.enqueuePendingGallery(filePath, fileName, 'video');
      logInfo(`相册写入权限未授权，已排队待回前台补登: ${fileName}`);
      return '';
    }
    try {
      const helper: photoAccessHelper.PhotoAccessHelper =
        photoAccessHelper.getPhotoAccessHelper(context);
      // r227：createAsset 的 title 不能含 . \ / : * ? " ' ` < > | { } [ ]（官方文档），
      // 文件名里常带“hotntubes.com”这种含点的，直接传会报 Title is invalid，
      // 相册登记失败（08:57:46 日志）。先把非法字符洗成下划线；洗完是空的就用“视频”。
      const rawTitle: string = fileName.substring(0, fileName.length - 4);
      let title: string = rawTitle.replace(/[.\/\\:*?"'`<>|{}\[\]]/g, '_');
      if (title.trim().length === 0) {
        title = '视频';
      }
      const uri: string = await helper.createAsset(photoAccessHelper.PhotoType.VIDEO, 'mp4',
        { title: title });
      const written: number = await MediaHelper.writeFileToUri(filePath, uri);
      if (written < 0) {
        logWarn(`视频写进相册失败: ${fileName}`);
        return '';
      }
      // r332：记下「源路径 → 资产 URI」映射，删任务时好把相册这份一并删掉
      MediaHelper.recordGalleryCopy(context, filePath, uri);
      logInfo(`视频已登记进相册: ${fileName}（${written} 字节）`);
      return uri;
    } catch (e) {
      logWarn(`视频登记进相册失败: ${(e as Error).message}`);
      return '';
    }
  }

  /**
   * r330：把下好的图片登记进系统相册（与 registerVideoInGallery 同一套做法）。
   * 背景同 r223：只写公共下载目录不会触发媒体库登记，相册里看不见图片。
   * 图片走 PhotoType.IMAGE + 真实扩展名建资产再拷内容；下载目录原文件不动。
   * 调用方（ImageExtensionFixer）已按文件头魔数确认过这是真图片且扩展名已纠正，
   * 这里再按扩展名兜底校验一次。登记失败只记日志，不影响下载收尾。
   */
  static async registerImageInGallery(context: common.UIAbilityContext,
    filePath: string, fileName: string): Promise<boolean> {
    // r332：先把上下文存下，删任务同步删相册副本时兜底用（见 deleteGalleryCopies）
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
    // createAsset 的扩展名口径与文件系统一致即可；jpeg 归一成 jpg（同一格式）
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
    // r573：单一正本去重（见 shouldSkipGalleryCopy）
    if (MediaHelper.shouldSkipGalleryCopy(filePath, fileName)) {
      return true;
    }
    // r710：与视频同口径——后台不申请权限，未授权就排队等回前台补登
    if (!MediaHelper.hasGalleryWritePermission()) {
      MediaHelper.enqueuePendingGallery(filePath, fileName, 'image');
      logInfo(`相册写入权限未授权，图片已排队待回前台补登: ${fileName}`);
      return false;
    }
    try {
      const helper: photoAccessHelper.PhotoAccessHelper =
        photoAccessHelper.getPhotoAccessHelper(context);
      // title 非法字符口径与视频登记一致（r227），洗成下划线；空了用“图片”兜底
      const rawTitle: string = fileName.substring(0, dot);
      let title: string = rawTitle.replace(/[.\/\\:*?"'`<>|{}\[\]]/g, '_');
      if (title.trim().length === 0) {
        title = '图片';
      }
      const uri: string = await helper.createAsset(photoAccessHelper.PhotoType.IMAGE, ext,
        { title: title });
      const written: number = await MediaHelper.writeFileToUri(filePath, uri);
      if (written < 0) {
        logWarn(`图片写进相册失败: ${fileName}`);
        return false;
      }
      // r332：记下「源路径 → 资产 URI」映射，删任务时好把相册这份一并删掉
      MediaHelper.recordGalleryCopy(context, filePath, uri);
      logInfo(`图片已登记进相册: ${fileName}（${written} 字节）`);
      return true;
    } catch (e) {
      logWarn(`图片登记进相册失败: ${(e as Error).message}`);
      return false;
    }
  }

  // ---------------- r710：相册权限前台预检 + 待补登队列 ----------------
  // 后台转码完成时申请相册权限会抛「Common inner error」且不弹窗（鸿蒙禁止
  // 后台拉起授权弹窗）。改为：后台只用 checkAccessTokenSync 同步预检（不弹窗、
  // 不抛异常），已授权照常登记；未授权则把文件落盘排队，等回到前台由
  // EntryAbility.onForeground 调 flushPendingGallery 申请权限并批量补登。

  /** r710：相册写入权限是否已授予（纯同步查询，绝不弹窗、绝不抛异常） */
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

  /** r710：把一份未登记的文件排进待补登队列（落盘，按 path 去重） */
  private static enqueuePendingGallery(filePath: string, fileName: string, kind: string): void {
    const ctx: common.UIAbilityContext | null = MediaHelper.galleryMapContext;
    if (ctx === null) {
      return;
    }
    try {
      const list: PendingGalleryItem[] = MediaHelper.loadPendingGallery();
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

  /** r710：从待补登队列移除一份（补登成功或文件已不存在时调用） */
  private static removePendingGallery(filePath: string): void {
    const ctx: common.UIAbilityContext | null = MediaHelper.galleryMapContext;
    if (ctx === null) {
      return;
    }
    try {
      const list: PendingGalleryItem[] = MediaHelper.loadPendingGallery();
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

  /** r710：回前台时批量补登。前台有 UI 上下文，可正常弹权限窗；带节流防骚扰。 */
  static async flushPendingGallery(context: common.UIAbilityContext): Promise<void> {
    MediaHelper.stashGalleryContext(context);
    const list: PendingGalleryItem[] = MediaHelper.loadPendingGallery();
    if (list.length === 0) {
      return;
    }
    // 未授权则申请一次（此时在前台，能弹窗）；5 分钟内拒绝过就不再反复骚扰
    if (!MediaHelper.hasGalleryWritePermission()) {
      const now: number = Date.now();
      if (now - MediaHelper.lastGalleryPromptAt < 5 * 60 * 1000) {
        return;
      }
      MediaHelper.lastGalleryPromptAt = now;
      try {
        const atm: abilityAccessCtrl.AtManager = abilityAccessCtrl.createAtManager();
        const wr = await atm.requestPermissionsFromUser(context, ['ohos.permission.WRITE_IMAGEVIDEO']);
        if (wr.authResults.length === 0 || wr.authResults[0] !== 0) {
          logInfo('回前台补登：相册权限未授权，保留队列，稍后可再试');
          return;
        }
      } catch (e) {
        logWarn(`回前台补登申请相册权限失败: ${(e as Error).message}`);
        return;
      }
    }
    // 逐个补登：登记成功后出队；文件已被用户删除的也清掉，避免队列永久残留
    for (const item of list.slice()) {
      let exists: boolean = false;
      try {
        exists = fs.accessSync(item.path);
      } catch (e) {
        exists = false;
      }
      if (!exists) {
        MediaHelper.removePendingGallery(item.path);
        continue;
      }
      try {
        if (item.kind === 'image') {
          await MediaHelper.registerImageInGallery(context, item.path, item.name);
        } else {
          await MediaHelper.registerVideoInGallery(context, item.path, item.name);
        }
        // 登记方法内部已记映射并去重；能走到这里且映射里有它就视为成功出队
        if (MediaHelper.hasGalleryCopy(item.path)) {
          MediaHelper.removePendingGallery(item.path);
          logInfo(`回前台补登相册成功: ${item.name}`);
        }
      } catch (e) {
        logWarn(`回前台补登相册失败，保留队列: ${item.name} (${(e as Error).message})`);
      }
    }
  }

  // ---------------- r332：相册副本映射与同步删除 ----------------
  // 登记进相册的是拷进媒体库的另一份文件：删任务时引擎只删下载目录那份，
  // 相册副本不会跟着没（r331 真机实证：文件管理器里删干净了、相册里还在）。
  // 登记的两个入口（视频由引擎调、图片由 ImageExtensionFixer 调）都经过上面
  // 两个 register 方法，在那里把「源文件路径 → 资产 URI」记进 filesDir 下的
  // JSON 即可全覆盖，不用碰引擎。映射进程内懒加载、改完即落盘、文件坏了重置。

  /** 最近一次登记/删除用过的 Ability 上下文（映射文件要落在它的 filesDir 里） */
  private static galleryMapContext: common.UIAbilityContext | null = null;
  /** 源路径 → 资产 URI 的映射（null = 还没加载） */
  private static galleryMap: Map<string, string> | null = null;
  private static readonly GALLERY_MAP_NAME: string = 'gallery-copies.json';

  // r333：「同步删除相册副本」开关——状态只存 MediaHelper 名下（SettingsStore
  // 是红线、不加字段），与映射同一套 filesDir JSON 机制，另起一个小文件免
  // 污染映射表。默认开（保持 r332 行为）；设置页开关经 getter/setter 读写，
  // deleteGalleryCopies 入口单点查开关，全部删除路径（首页/文件页）一律覆盖。
  private static readonly GALLERY_SYNC_NAME: string = 'gallery-sync.json';
  /** 开关缓存（null = 还没读盘；读不到 / 坏了按默认开） */
  private static gallerySyncDelete: boolean | null = null;

  // r710：待补登相册队列——落盘 JSON，与映射表共用 filesDir 机制
  private static readonly PENDING_GALLERY_NAME: string = 'gallery-pending.json';
  private static pendingGallery: PendingGalleryItem[] | null = null;
  /** 上次弹相册权限申请的时刻（节流，拒绝后 5 分钟内不再弹） */
  private static lastGalleryPromptAt: number = 0;

  /** r710：懒加载待补登队列（读不到 / 坏了给空表） */
  private static loadPendingGallery(): PendingGalleryItem[] {
    if (MediaHelper.pendingGallery !== null) {
      return MediaHelper.pendingGallery;
    }
    const list: PendingGalleryItem[] = [];
    MediaHelper.pendingGallery = list;
    const ctx: common.UIAbilityContext | null = MediaHelper.galleryMapContext;
    if (ctx === null) {
      return list;
    }
    try {
      const path: string = `${ctx.filesDir}/${MediaHelper.PENDING_GALLERY_NAME}`;
      const stat: fs.Stat = fs.statSync(path);
      if (stat.size > 0) {
        const file: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY);
        try {
          const buf: ArrayBuffer = new ArrayBuffer(stat.size);
          fs.readSync(file.fd, buf, { offset: 0, length: stat.size });
          const text: string = new util.TextDecoder().decodeToString(new Uint8Array(buf));
          const arr: PendingGalleryItem[] = JSON.parse(text) as PendingGalleryItem[];
          for (const it of arr) {
            if (it && typeof it.path === 'string' && typeof it.name === 'string' &&
              it.path.length > 0 && it.name.length > 0) {
              list.push(it);
            }
          }
        } finally {
          fs.closeSync(file);
        }
      }
    } catch (e) {
      // 文件不存在或已损坏：空表重来
    }
    return list;
  }

  /** r710：待补登队列落盘（best-effort） */
  private static savePendingGallery(): void {
    const ctx: common.UIAbilityContext | null = MediaHelper.galleryMapContext;
    const list: PendingGalleryItem[] | null = MediaHelper.pendingGallery;
    if (ctx === null || list === null) {
      return;
    }
    try {
      const path: string = `${ctx.filesDir}/${MediaHelper.PENDING_GALLERY_NAME}`;
      const file: fs.File = fs.openSync(path,
        fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(file.fd, JSON.stringify(list));
      } finally {
        fs.closeSync(file);
      }
    } catch (e) {
      logWarn(`待补登队列保存失败: ${(e as Error).message}`);
    }
  }

  /** 读「同步删除相册副本」开关（默认 true） */
  static getGallerySyncDeleteEnabled(context?: common.UIAbilityContext): boolean {
    if (context) {
      MediaHelper.stashGalleryContext(context);
    }
    if (MediaHelper.gallerySyncDelete !== null) {
      return MediaHelper.gallerySyncDelete;
    }
    let enabled: boolean = true;
    const ctx: common.UIAbilityContext | null = MediaHelper.galleryMapContext;
    if (ctx !== null) {
      try {
        const path: string = `${ctx.filesDir}/${MediaHelper.GALLERY_SYNC_NAME}`;
        const stat: fs.Stat = fs.statSync(path);
        if (stat.size > 0) {
          const file: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY);
          try {
            const buf: ArrayBuffer = new ArrayBuffer(stat.size);
            fs.readSync(file.fd, buf, { offset: 0, length: stat.size });
            const text: string = new util.TextDecoder().decodeToString(new Uint8Array(buf));
            const obj: Record<string, boolean> = JSON.parse(text) as Record<string, boolean>;
            if (typeof obj['syncDelete'] === 'boolean') {
              enabled = obj['syncDelete'];
            }
          } finally {
            fs.closeSync(file);
          }
        }
      } catch (e) {
        // 文件不存在或已损坏：默认开
      }
    }
    MediaHelper.gallerySyncDelete = enabled;
    return enabled;
  }

  /** 写「同步删除相册副本」开关（改完即落盘，best-effort） */
  static setGallerySyncDeleteEnabled(enabled: boolean, context?: common.UIAbilityContext): void {
    if (context) {
      MediaHelper.stashGalleryContext(context);
    }
    MediaHelper.gallerySyncDelete = enabled;
    const ctx: common.UIAbilityContext | null = MediaHelper.galleryMapContext;
    if (ctx === null) {
      return;
    }
    try {
      const obj: Record<string, boolean> = { 'syncDelete': enabled };
      const path: string = `${ctx.filesDir}/${MediaHelper.GALLERY_SYNC_NAME}`;
      const file: fs.File = fs.openSync(path,
        fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(file.fd, JSON.stringify(obj));
      } finally {
        fs.closeSync(file);
      }
    } catch (e) {
      logWarn(`相册副本同步开关保存失败: ${(e as Error).message}`);
    }
  }

  /** 记住一个可用的 Ability 上下文 */
  private static stashGalleryContext(context: common.UIAbilityContext): void {
    MediaHelper.galleryMapContext = context;
  }

  /** 懒加载映射（首次用到时读盘；读不到 / 坏了给空表，登记会重新记） */
  private static loadGalleryMap(): Map<string, string> {
    if (MediaHelper.galleryMap !== null) {
      return MediaHelper.galleryMap;
    }
    const map: Map<string, string> = new Map<string, string>();
    MediaHelper.galleryMap = map;
    const ctx: common.UIAbilityContext | null = MediaHelper.galleryMapContext;
    if (ctx === null) {
      return map;
    }
    try {
      const path: string = `${ctx.filesDir}/${MediaHelper.GALLERY_MAP_NAME}`;
      const stat: fs.Stat = fs.statSync(path);
      if (stat.size > 0) {
        const file: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY);
        try {
          const buf: ArrayBuffer = new ArrayBuffer(stat.size);
          fs.readSync(file.fd, buf, { offset: 0, length: stat.size });
          const text: string = new util.TextDecoder().decodeToString(new Uint8Array(buf));
          const obj: Record<string, string> = JSON.parse(text) as Record<string, string>;
          for (const k of Object.keys(obj)) {
            const v: string = obj[k];
            if (typeof v === 'string' && v.length > 0) {
              map.set(k, v);
            }
          }
        } finally {
          fs.closeSync(file);
        }
      }
    } catch (e) {
      // 文件不存在或已损坏：空表重来
    }
    return map;
  }

  /** 映射落盘（best-effort，失败只记日志） */
  private static saveGalleryMap(): void {
    const ctx: common.UIAbilityContext | null = MediaHelper.galleryMapContext;
    const map: Map<string, string> | null = MediaHelper.galleryMap;
    if (ctx === null || map === null) {
      return;
    }
    try {
      const obj: Record<string, string> = {};
      map.forEach((v: string, k: string): void => {
        obj[k] = v;
      });
      const path: string = `${ctx.filesDir}/${MediaHelper.GALLERY_MAP_NAME}`;
      const file: fs.File = fs.openSync(path,
        fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(file.fd, JSON.stringify(obj));
      } finally {
        fs.closeSync(file);
      }
    } catch (e) {
      logWarn(`相册副本映射保存失败: ${(e as Error).message}`);
    }
  }

  /** 登记成功后记一笔映射（失败不影响登记结果本身） */
  private static recordGalleryCopy(context: common.UIAbilityContext, sourcePath: string, assetUri: string): void {
    try {
      MediaHelper.stashGalleryContext(context);
      const map: Map<string, string> = MediaHelper.loadGalleryMap();
      map.set(sourcePath, assetUri);
      MediaHelper.saveGalleryMap();
    } catch (e) {
      logWarn(`相册副本映射记录失败: ${(e as Error).message}`);
    }
  }

  /**
   * r632：收敛后的隐藏播放兜底副本路径。放在 filesDir/.playback_backup（不是
   * filesDir/downloads），FileLister 只扫公共下载目录与沙箱 downloads，不会列到它，
   * 因此既能在媒体库路径播放失败时兜底，又不会在软件文件页/文件管理器里造成重复观感。
   * 文件名以 .playback_backup 目录隔离，删任务时一并清理。
   */
  static playbackBackupPath(context: common.Context, fileName: string): string {
    return `${context.filesDir}/.playback_backup/${fileName}`;
  }

  /**
   * r630：媒体库资产 URI → 第三方应用可访问的媒体沙箱路径。
   * 华为官方文档《How to Properly Manage Media Assets》给出的对应关系：
   *   URI  file://media/Photo/222/VID_1234567890_321/B.mp4
   *   Path /data/storage/el2/media/Photo/222/VID_1234567890_321/B.mp4
   * 即把 file://media/ 前缀换成 /data/storage/el2/media/，其余逐段一致。
   * 转不出来（非媒体库 URI）返回 ''，调用方据此放弃收敛、保留原文件。
   */
  static mediaUriToSandboxPath(uri: string): string {
    const prefix: string = 'file://media/';
    if (uri.startsWith(prefix)) {
      return `/data/storage/el2/media/${uri.substring(prefix.length)}`;
    }
    return '';
  }

  /**
   * r634：判断某源路径是否已登记过相册（存量去重迁移用）。
   * 只读，不建资产、不改映射。
   */
  static hasGalleryCopy(sourcePath: string): boolean {
    return MediaHelper.loadGalleryMap().has(sourcePath);
  }

  /**
   * r634：把「源路径 → 资产 URI」映射的键从一个路径换成另一个。
   * 存量迁移把公共目录正本搬回沙箱后，task.filePath 变了，删任务时 UI 传的是新路径；
   * 不改键的话 deleteGalleryCopies 会找不到资产，相册那份就删不掉了。
   */
  static remapGalleryCopy(oldPath: string, newPath: string): void {
    try {
      if (oldPath.length === 0 || newPath.length === 0 || oldPath === newPath) {
        return;
      }
      const map: Map<string, string> = MediaHelper.loadGalleryMap();
      const uri: string | undefined = map.get(oldPath);
      if (uri !== undefined && uri.length > 0) {
        map.delete(oldPath);
        map.set(newPath, uri);
        MediaHelper.saveGalleryMap();
        logInfo(`相册副本映射已切换: ${oldPath} -> ${newPath}`);
      }
    } catch (e) {
      logWarn(`相册副本映射切换失败: ${(e as Error).message}`);
    }
  }

  /**
   * r332：删任务时同步删相册副本。UI 层在 engine.deleteTask 之后把被删文件的
   * 路径批量传进来；有映射的资产经 MediaAssetChangeRequest.deleteAssets 删除
   * （SDK 文档口径：删掉的资产移入回收站；该 API 本身不弹系统确认框）。
   * best-effort：无映射直接跳过、任何失败只记日志、绝不抛回删除流程。
   * 整批删失败时退到逐个删：成功或资产已不存在（14000002）的摘掉映射，
   * 其余保留映射、下次删除时再试。单次调用上限 300 个，按 300 分片。
   */
  static async deleteGalleryCopies(paths: string[], context?: common.UIAbilityContext): Promise<GalleryDeleteResult> {
    try {
      if (!paths || paths.length === 0) {
        return { failedPaths: [], removedCount: 0 };
      }
      // r333：开关单点收口——关了就整批跳过，调用点（首页/文件页）不感知
      if (!MediaHelper.getGallerySyncDeleteEnabled(context)) {
        logInfo('同步删相册副本已关闭，跳过');
        return { failedPaths: [], removedCount: 0 };
      }
      if (context) {
        MediaHelper.stashGalleryContext(context);
      }
      const map: Map<string, string> = MediaHelper.loadGalleryMap();
      const hitPaths: string[] = [];
      const hitUris: string[] = [];
      for (const p of paths) {
        const u: string | undefined = map.get(p);
        if (u !== undefined && u.length > 0) {
          hitPaths.push(p);
          hitUris.push(u);
        }
      }
      if (hitUris.length === 0) {
        return { failedPaths: [], removedCount: 0 };
      }
      const ctx: common.UIAbilityContext | null = MediaHelper.galleryMapContext;
      if (ctx === null) {
        logWarn('删除相册副本失败: 无可用上下文');
        return { failedPaths: hitPaths.slice(), removedCount: 0 };
      }
      // 与登记同一道权限（已授权不再弹窗）
      try {
        const atm: abilityAccessCtrl.AtManager = abilityAccessCtrl.createAtManager();
        const res = await atm.requestPermissionsFromUser(ctx, ['ohos.permission.WRITE_IMAGEVIDEO']);
        if (res.authResults.length === 0 || res.authResults[0] !== 0) {
          logWarn('删除相册副本失败: 相册写入权限未授权');
          return { failedPaths: hitPaths.slice(), removedCount: 0 };
        }
      } catch (e) {
        logWarn(`删除相册副本失败: 申请权限出错 ${(e as Error).message}`);
        return { failedPaths: hitPaths.slice(), removedCount: 0 };
      }
      const removed: Set<string> = new Set<string>();
      const failedPaths: string[] = [];
      let failed: number = 0;
      for (let start: number = 0; start < hitUris.length; start += 300) {
        const chunkUris: string[] = hitUris.slice(start, start + 300);
        const chunkPaths: string[] = hitPaths.slice(start, start + 300);
        try {
          await photoAccessHelper.MediaAssetChangeRequest.deleteAssets(ctx, chunkUris);
          for (const p of chunkPaths) {
            removed.add(p);
          }
        } catch (e) {
          for (let i: number = 0; i < chunkUris.length; i++) {
            try {
              await photoAccessHelper.MediaAssetChangeRequest.deleteAssets(ctx, [chunkUris[i]]);
              removed.add(chunkPaths[i]);
            } catch (e2) {
              if ((e2 as BusinessError).code === 14000002) {
                // 资产已不存在：目的已达，摘掉映射
                removed.add(chunkPaths[i]);
              } else {
                failed++;
                failedPaths.push(chunkPaths[i]);
              }
            }
          }
        }
      }
      if (removed.size > 0) {
        removed.forEach((p: string): void => {
          map.delete(p);
        });
        MediaHelper.saveGalleryMap();
        logInfo(`已同步删除相册副本: ${removed.size} 个`);
      }
      if (failed > 0) {
        logWarn(`删除相册副本失败: ${failed} 个未删掉`);
      }
      return { failedPaths: failedPaths, removedCount: removed.size };
    } catch (e) {
      logWarn(`删除相册副本失败: ${(e as Error).message}`);
      // r618：异常时保守全报失败，调用方中止任务删除保一致
      return { failedPaths: paths.slice(), removedCount: 0 };
    }
  }

  /** 导出文件到沙箱内的 files/Download（文件管理器看不到，仅作兜底） */
  static exportToSandboxDir(context: Context, filePath: string, fileName: string): string {
    const sandboxDir: string = `${context.filesDir}/../files/Download`;
    try {
      fs.mkdirSync(sandboxDir);
    } catch (e) {
      // 已存在
    }
    const dest: string = `${sandboxDir}/${fileName}`;
    try {
      fs.copyFileSync(filePath, dest);
      logInfo(`已导出到沙箱目录: ${dest}`);
      return dest;
    } catch (e) {
      logWarn(`导出失败: ${(e as Error).message}`);
      return '';
    }
  }

  /** 文件是否存在 */
  static fileExists(path: string): boolean {
    try {
      fs.accessSync(path);
      return true;
    } catch (e) {
      return false;
    }
  }

  /** 清理临时文件：下载目录里的 .tmp / .part / 未完成的残片，返回清理掉的文件数 */
  static cleanTempFiles(context: Context): number {
    // r164：下载目录就是系统“下载”目录（不再是沙箱子目录）；未确立就不清。
    const dir: string = MediaHelper.downloadDir(context);
    if (dir.length === 0) {
      return 0;
    }
    let cleaned = 0;
    try {
      const names: string[] = fs.listFileSync(dir);
      for (const name of names) {
        if (name.endsWith('.tmp') || name.endsWith('.part') || name.endsWith('.crdownload')) {
          try {
            fs.unlinkSync(`${dir}/${name}`);
            cleaned++;
          } catch (e) {
            // 删不掉就跳过
          }
        }
      }
    } catch (e) {
      logWarn(`清理临时文件失败: ${(e as Error).message}`);
    }
    logInfo(`临时文件清理完成: ${cleaned} 个`);
    return cleaned;
  }

  /** 取下载目录总大小（字节） */
  static downloadDirSize(context: Context): number {
    const dir: string = MediaHelper.downloadDir(context);
    if (dir.length === 0) {
      return 0;
    }
    let total = 0;
    try {
      const names: string[] = fs.listFileSync(dir);
      for (const name of names) {
        try {
          const stat: fs.Stat = fs.statSync(`${dir}/${name}`);
          total += stat.size;
        } catch (e) {
          // 忽略
        }
      }
    } catch (e) {
      // 目录不存在
    }
    return total;
  }

  /**
   * 下载目录路径（r165）：直接就是系统“下载”公共目录本身（手机上是
   * Download/com.example.onedm.lite，文件管理器“下载”里直接可见），
   * 由 PublicDownloadDir 确立（手机走选择器 DOWNLOAD 模式取目录 URI 直接用，
   * 平板走 Environment + 权限）。
   * 不再往下面拼子文件夹（r164 还拼了 store.downloadDir，下载落在
   * Download/com.example.onedm.lite/downloads，与导出位置不一致）。
   * 未确立返回 ''，调用方处理；不再回落到应用专属目录（沙箱里的文件管理器看不到、
   * 系统播放器也读不到，静默回落只会让文件“消失”）。
   */
  static downloadDir(context: Context): string {
    const pub: string = PublicDownloadDir.resolveDir();
    if (pub.length === 0) {
      // r604：启动扫描期公共目录尚未确立属正常初始化顺序（新下载
      // 入队时 ensurePublicDirPath 会确立），降 info 免误报
      logInfo('系统下载目录尚未确立（启动期正常，入队下载时自动确立）');
      return '';
    }
    try {
      fs.mkdirSync(pub);
    } catch (e) {
      // 已存在
    }
    return pub;
  }

  /**
   * 应用专属下载目录（沙箱 filesDir/downloads，r167 保底用）。
   * 公共目录授权在部分手机上立不起来时，下载先落这里，保证下载能用；
   * 完成后点“导出”可移到系统下载目录。
   */
  static sandboxDownloadDir(context: Context): string {
    const dir: string = `${context.filesDir}/downloads`;
    try {
      fs.mkdirSync(dir);
    } catch (e) {
      // 已存在
    }
    return dir;
  }

  /**
   * 下载实际用的目录（r167）：公共目录已确立就用它（Download/com.example.onedm.lite）；
   * 未确立走应用专属目录保底，不再返回 '' 拦下载。
   */
  static downloadDirForDownload(context: Context): string {
    const pub: string = PublicDownloadDir.resolveDir();
    if (pub.length > 0) {
      try {
        fs.mkdirSync(pub);
      } catch (e) {
        // 已存在
      }
      return pub;
    }
    return MediaHelper.sandboxDownloadDir(context);
  }

  /** 写一个文本文件到应用专属下载目录（沙箱），返回完整路径；专给“先写临时文件再导出到公共目录”的流程用。
   * r218：日志导出曾直接写公共目录，再调 exportToPublicDir 拷到同一位置——源和目标是同一个文件，
   * writeFileToUri 用 TRUNC 打开目标时先把源文件清成 0 字节，导出的日志就是空白的。临时文件必须落沙箱，
   * 导出时源（沙箱）和目标（公共目录）才是两个不同的文件。 */
  static writeTextFileToSandbox(context: Context, fileName: string, content: string): string {
    const dir: string = MediaHelper.sandboxDownloadDir(context);
    const path: string = `${dir}/${fileName}`;
    const file: fs.File = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(file.fd, content);
    } finally {
      fs.closeSync(file);
    }
    logInfo(`已写文本文件（沙箱）: ${path}`);
    return path;
  }

  /** 写一个文本文件到下载目录，返回完整路径；下载目录未确立时抛错（调用方弹提示） */
  static writeTextFile(context: Context, fileName: string, content: string): string {
    const dir: string = MediaHelper.downloadDir(context);
    if (dir.length === 0) {
      throw new Error('系统下载目录未确立，无法保存文件');
    }
    const path: string = `${dir}/${fileName}`;
    const file: fs.File = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(file.fd, content);
    } finally {
      fs.closeSync(file);
    }
    logInfo(`已写文本文件: ${path}`);
    return path;
  }

  /** 从下载目录读一个文本文件（不存在返回空串） */
  static readTextFile(context: Context, fileName: string): string {
    const dir: string = MediaHelper.downloadDir(context);
    if (dir.length === 0) {
      return '';
    }
    const path: string = `${dir}/${fileName}`;
    try {
      const file: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY);
      try {
        const stat: fs.Stat = fs.statSync(path);
        const buf: ArrayBuffer = new ArrayBuffer(stat.size);
        fs.readSync(file.fd, buf, { offset: 0, length: stat.size });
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
    const mime: string = MediaHelper.mimeOf(fileName);
    logInfo(`打开文件: ${uri}（${mime}）`);
    try {
      await context.startAbility({
        action: 'ohos.want.action.viewData',
        uri: uri,
        type: mime,
        flags: wantConstant.Flags.FLAG_AUTH_READ_URI_PERMISSION
      });
      return true;
    } catch (e) {
      logWarn(`打开文件失败: ${(e as Error).message}`);
      return false;
    }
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

  /**
   * r175：公共目录副本是否完整——与源文件比大小。源文件还在时，必须大小完全
   * 相等才算完整；r176：偏小是写了一半的残留，偏大是写循环失控写坏的（如 152 MB
   * 被写成 10.19 GB），两种都不能直接打开（播放器会报格式不支持/文件受损），
   * 应重新导出。源文件已不在（删了）时无法比对，信任已存在的副本（findPublicCopy
   * 只认大小 > 0）。
   */
  static isPublicCopyComplete(publicPath: string, srcPath: string): boolean {
    try {
      const pubStat: fs.Stat = fs.statSync(publicPath);
      let srcStat: fs.Stat;
      try {
        srcStat = fs.statSync(srcPath);
      } catch (e) {
        // 源文件已不在，无法比对：信任已存在的副本
        return true;
      }
      if (pubStat.size === srcStat.size) {
        return true;
      }
      logWarn(`公共目录副本大小不一致: ${publicPath} ${pubStat.size} 字节 ≠ 源文件 ${srcStat.size} 字节，重新导出`);
      return false;
    } catch (e) {
      return false;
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
   * 用系统“保存”选择器把文件存到用户选的位置（r167：公共下载目录授权在部分手机上
   * 立不起来，导出/打开不能再只靠它；r168：改成按 URI 写）。须在用户点“导出/打开”的
   * 操作时机调用；不要在后台定时任务里调。返回保存后的文件 URI；用户取消或失败返回 ''。
   * 不对返回的 URI 调 persist/activate。
   * 写法注意：选择器的授权只认 URI 本身。fs.copyFileSync 只认文件系统路径，传 URI
   * 会报 Operation not permitted；把 URI 转成原始路径再拷也不行（应用没有那条原始
   * 路径的写权限）。正确写法是 fs.open(URI) 打开它（fs.open 接受 URI，会走选择器
   * 的授权），再把源文件内容分块写进去。r169：必须用异步版 fs.open/read/write/
   * close（await），同步版在主线程上拷大文件会堵住 UI、报 APP_FREEZE。
   * r173：写循环抽到 writeFileToUri（与 tryExportPreset 共用）。
   */
  static async exportViaSavePicker(context: common.UIAbilityContext, filePath: string,
    fileName: string): Promise<string> {
    try {
      const opts: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
      opts.newFileNames = [fileName];
      const vp: picker.DocumentViewPicker = new picker.DocumentViewPicker(context);
      const uris: Array<string> = await vp.save(opts);
      if (!uris || uris.length === 0) {
        logWarn('保存选择器：用户取消');
        return '';
      }
      const destUri: string = uris[0];
      const written: number = await MediaHelper.writeFileToUri(filePath, destUri);
      if (written < 0) {
        return '';
      }
      const savedPath: string = MediaHelper.fileUriToPath(destUri);
      logInfo(`已通过保存选择器导出到: ${savedPath.length > 0 ? savedPath : destUri}（${written} 字节）`);
      return destUri;
    } catch (e) {
      logWarn(`保存选择器导出失败: ${(e as Error).message}`);
      return '';
    }
  }

  /** 按扩展名猜 MIME 类型（r175：音视频改成具体类型，让播放器直接选对解封装器；其余保持原样） */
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
      // r568：此前 .ts 落通配 */*，系统打开必报无关联应用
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
    if (lower.endsWith('.jpg') || lower.endsWith('.jpeg') || lower.endsWith('.png') || lower.endsWith('.gif') || lower.endsWith('.webp')) {
      return 'image/*';
    }
    if (lower.endsWith('.pdf')) {
      return 'application/pdf';
    }
    if (lower.endsWith('.txt') || lower.endsWith('.srt') || lower.endsWith('.vtt') || lower.endsWith('.log')) {
      return 'text/plain';
    }
    if (lower.endsWith('.html') || lower.endsWith('.htm')) {
      return 'text/html';
    }
    if (lower.endsWith('.zip') || lower.endsWith('.rar') || lower.endsWith('.7z')) {
      return 'application/zip';
    }
    if (lower.endsWith('.apk')) {
      return 'application/vnd.android.package-archive';
    }
    return '*/*';
  }

  /**
   * r295：是否为视频文件（内置播放器分流用）。mimeOf 能给出 video 类型之外，
   * 再补 mimeOf 只给通配类型的常见视频扩展名（.ts/.mov/.avi 等）。
   */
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

  /**
   * r344：是否为图片文件（内置图片查看器分流用，与 isVideoFile 同位）。
   * 只认查看器能直接解码显示的常见位图扩展名，大小写不敏感。
   */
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
