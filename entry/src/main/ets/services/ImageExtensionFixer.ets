/**
 * 图片扩展名纠正（r321，原创实现）
 *
 * 背景：图片的扩展名是在解析/建任务时按地址猜的，经常猜错——抖音图片 CDN 对
 * 下载栈（Aria2）按原图格式出字节（多半是 JPEG），文件名却可能被猜成 .webp /
 * .png。内容与扩展名对不上时，鸿蒙文件管理器拒绝预览（用户实机报“打开显示
 * 未知类型”），照片本身其实是好的。
 *
 * 做法（通用规则，不针对任何站点）：任务一完成，读文件头 12 字节按魔数认真实
 * 格式；与当前扩展名不一致（.jpg/.jpeg 视为同一个）就把文件改名成正确扩展名，
 * 再走 DownloadEngine.repointTaskFile 把引擎内存 + 落库的任务记录一起指到新名
 * （打开/分享/详情/删除都按任务记录走，必须同步更新，只改盘上文件记录会对不上）。
 *
 * 挂载点：EntryAbility 在引擎 init 之后注册一个状态监听（进程级、与页面无关）。
 * 引擎 onTaskCompleted 先 emitStatus 再跑自动转码/移动/相册登记链；本监听在
 * emitStatus 里同步完成改名 + repoint（repoint 的内存字段更新在其首个 await
 * 之前同步完成），所以后面的自动移动读到的已经是新路径/新名，不会移错。
 * 幂等：repoint 与自动移动都会再 emitStatus，监听会再进一次，但此时扩展名已
 * 与内容一致，直接 no-op，不会循环改名。
 *
 * 范围：只处理扩展名属于图片集合、且魔数认得出另一种已知图片格式的已完成任务。
 * 视频/压缩包/未知魔数一律不动；目标文件名已存在就跳过（不覆盖别人的文件）。
 *
 * r330 追加：图片登记进系统相册。背景同视频的 r223——只写公共下载目录不会触发
 * 媒体库登记，相册里看不见图（用户实机报“下载的图片在相册看不见”，且多为真
 * WebP：服务器就出 WebP、扩展名没错，纠正帮不上忙，必须主动登记）。做法：纠正
 * 收尾后，对最终文件（魔数确认是真图片）调 MediaHelper.registerImageInGallery
 * 把内容拷进媒体库资产，口径与视频登记一致。登记是异步 best-effort：成功记
 * “图片已登记进相册”；失败只记日志、文件与任务不动。按任务 id 做成功幂等
 * （引擎自动移动会再 emitStatus，同一任务只登记成功一次；在途防并发重复）；
 * 失败不置幂等，后续状态再来可重试（例如文件被引擎自动移动前读失败的那次）。
 * r332 追加：真 WebP 转 JPEG（用户实机报“格式还是 webp”）。不走 FFmpeg
 * （NAPI 面只有流复制入口、cpp 是红线），改用系统多媒体 @ohos.multimedia.image
 * 纯 ArkTS 解码重编码：ImageSource 解码 → PixelMap → ImagePacker 以
 * image/jpeg、质量 92 打包到临时文件，验非空才改名就位，再删原图、走同一套
 * repoint 更新任务记录，最后登记 .jpg 进相册。转换在状态回调之后异步进行、
 * 不阻塞收尾；任一步失败都保留原图按原格式登记，绝不丢文件。详见 afterFix / convertWebpToJpeg。
 * r397 追加：动图 WebP（帧数 > 1）不转码——转 JPEG 只剩第一帧、动画就没了。
 * afterFix 在分流前先数帧数（ImageSource.getFrameCount），动图直接按原格式
 * 登记 .webp；静态图与帧数读不到（未知）时才走 r332 的转 JPEG 流程。
 * r499 追加：启动补扫（sweepCompletedTasks）。背景：用户报小红书图文在
 * 「已完成列表」里仍显示 .webp——核查结论是改指本身没问题（repointTaskFile
 * 从目标路径派生 fileName、与 filePath 同步赋值再落库，name/path 不会分家），
 * 真正的缺口是转换是异步的：任务完成到转完 JPEG 之间应用被杀/被系统回收，
 * 这条任务就永远停在 .webp 记录上——状态监听只在状态变化时触发，引擎 init
 * 加载已完成任务不发状态，之后再没有任何入口重跑纠正。补扫在 register 时
 * 对全部已完成任务做一次性体检，只对「文件确实还欠处理」的任务重走
 * fix + afterFix：真 WebP 且静态（待转）、或名实不符（待改名）；名实相符的
 * 健康文件一律不碰——afterFix 会登记相册，健康文件重走等于每次启动往相册
 * 里重复塞图（galleryDone 只是进程内幂等）。动图 WebP 保持 .webp 是正确
 * 终态且完成时已登记过，同样跳过。源 .webp 残留另已核实不存在：
 * convertWebpToJpeg 成功后 unlinkSync 删源文件，repointTaskFile 对沙箱
 * 原件也有同名清理，两处都不用改。
 */
import fs from '@ohos.file.fs';
import common from '@ohos.app.ability.common';
import image from '@ohos.multimedia.image';
import { DownloadEngine } from './DownloadEngine';
import { TempDirs } from './TempDirs';
import { DownloadTaskInfo, TaskStatus } from '../models/DownloadTask';
import { logInfo, logWarn } from '../utils/Logger';

/** 纠正后的最终文件（登记相册用）；null 表示这个任务不归图片流程管 */
interface FinalImageFile {
  path: string;
  name: string;
}

export class ImageExtensionFixer {
  private static registered: boolean = false;
  /** r499：启动补扫是否已跑过（一进程一次） */
  private static swept: boolean = false;
  /** register 时存下的 Ability 上下文（相册登记要用；引擎的上下文是私有的拿不到） */
  private static abilityContext: common.UIAbilityContext | null = null;
  /** 正在纠正的任务（防重入；纠正本身是同步的，这里只是双保险） */
  private static fixing: Set<string> = new Set<string>();
  /** 已成功登记进相册的任务 id（成功幂等：一任务一份相册拷贝） */
  private static galleryDone: Set<string> = new Set<string>();
  /** 正在登记中的任务 id（防并发重复登记） */
  private static galleryInFlight: Set<string> = new Set<string>();
  /** 593修复(6A): 登记在途时按任务 id 暂存最新待登记文件，避免自动移动后的新路径请求丢失 */
  private static galleryPending: Map<string, FinalImageFile> = new Map<string, FinalImageFile>();
  /** r332：正在转 JPEG 的「任务 id|路径」（防同一文件并发重复转） */
  private static convertInFlight: Set<string> = new Set<string>();
  /** r332：转 JPEG 失败过的「任务 id|路径」（不再重试，后续状态直接登记原图） */
  private static convertFailed: Set<string> = new Set<string>();
  /** r751：已被某次改名/转换认领的目标路径（防两任务同目标互相覆盖） */
  private static claimedPaths: Set<string> = new Set<string>();
  /** r751：完成/失败集合上限，超限淘汰最旧，防长驻进程无界增长 */
  private static readonly DONE_SET_LIMIT: number = 1000;
  /** 会被检查的图片扩展名集合（小写，不含点） */
  private static readonly IMAGE_EXTS: Array<string> = ['jpg', 'jpeg', 'png', 'webp', 'gif', 'avif', 'bmp'];

  /** r751：有界集合登记——超 DONE_SET_LIMIT 时按插入序淘汰最旧 */
  private static addBounded(set: Set<string>, key: string): void {
    set.add(key);
    while (set.size > ImageExtensionFixer.DONE_SET_LIMIT) {
      let oldest: string = '';
      for (const v of set.values()) {
        oldest = v;
        break;
      }
      if (oldest.length === 0) {
        break;
      }
      set.delete(oldest);
    }
  }

  /** 在 EntryAbility 里引擎 init 之后调用一次：挂进程级状态监听 */
  static register(context?: common.UIAbilityContext): void {
    if (context) {
      ImageExtensionFixer.abilityContext = context;
    }
    if (ImageExtensionFixer.registered) {
      return;
    }
    ImageExtensionFixer.registered = true;
    DownloadEngine.getInstance().addStatusListener((task: DownloadTaskInfo): void => {
      if (task.status === TaskStatus.COMPLETED) {
        const finalFile: FinalImageFile | null = ImageExtensionFixer.fix(task);
        if (finalFile !== null) {
          ImageExtensionFixer.afterFix(task.id, finalFile);
        }
      }
    });
    // r499：启动补扫——捞回上次会话里没跑完图片后处理的已完成任务
    // （register 在引擎 init 之后调用，此时任务表已全量加载）
    if (!ImageExtensionFixer.swept) {
      ImageExtensionFixer.swept = true;
      ImageExtensionFixer.sweepCompletedTasks().catch((e: Error) => {
        logWarn(`ImageSweep 启动补扫异常: ${e.message}`);
      });
    }
  }

  /**
   * r499：启动补扫。对引擎里全部已完成任务做一次性体检，只把「文件确实
   * 还欠处理」的任务重新送进 fix + afterFix（与完成时的监听路径同一套）：
   * - 内容是真 WebP 且静态（帧数 <= 1 或读不到）：转换没跑完，补转；
   *   动图（帧数 > 1）保持 .webp 是正确终态、完成时已登记过，跳过。
   * - 名实不符（魔数格式 != 当前扩展名）：改名没跑完，补改名 + 登记。
   * - 名实相符的其余图片：完成链已跑全，一律不碰——重走 afterFix 会
   *   重复登记相册（galleryDone 只是进程内幂等，跨启动不记得）。
   * getAllTasks 返回的是克隆，fix 只读它的 id/路径/名、改指按 id 落到
   * 引擎里的活对象上，安全。逐个串行跑（多是几次 12 字节读头，只有真
   * 欠处理的才走帧数统计与转换），不阻塞 register 返回。
   */
  private static async sweepCompletedTasks(): Promise<void> {
    const tasks: DownloadTaskInfo[] = DownloadEngine.getInstance().getAllTasks();
    let acted: number = 0;
    let scanned: number = 0;
    for (const task of tasks) {
      // 593修复(6A): 每补扫 20 个任务让出一次事件循环，避免连续同步访问文件阻塞 UI
      if (scanned >= 20) {
        scanned = 0;
        await new Promise<void>((resolve: () => void): void => {
          setTimeout((): void => {
            resolve();
          }, 0);
        });
      }
      scanned++;
      if (task.status !== TaskStatus.COMPLETED) {
        continue;
      }
      const name: string = task.fileName;
      const path: string = task.filePath;
      if (!name || !path) {
        continue;
      }
      const dot: number = name.lastIndexOf('.');
      if (dot <= 0) {
        continue;
      }
      const curExt: string = name.substring(dot + 1).toLowerCase();
      if (!ImageExtensionFixer.IMAGE_EXTS.includes(curExt)) {
        continue;
      }
      let exists: boolean = false;
      try {
        exists = fs.accessSync(path);
      } catch (e) {
        exists = false;
      }
      if (!exists) {
        continue;
      }
      const trueExt: string = ImageExtensionFixer.sniffImageExt(path);
      if (trueExt.length === 0) {
        continue;
      }
      if (trueExt === 'webp') {
        const frames: number = await ImageExtensionFixer.countWebpFrames(path);
        // 593修复(6A): 动图仅在扩展名已是 .webp 时跳过，否则仍走 fix 改名及 afterFix 原图登记
        if (frames > 1 && curExt === 'webp') {
          continue;
        }
      } else {
        const normalizedCur: string = curExt === 'jpeg' ? 'jpg' : curExt;
        if (trueExt === normalizedCur) {
          continue;
        }
      }
      // r692子任务C C-H18：补扫快照可能在异步统计帧数期间失效，处理前复核任务状态及路径、文件名。
      const currentTask: DownloadTaskInfo | undefined = DownloadEngine.getInstance().getTask(task.id);
      if (!currentTask || currentTask.status !== TaskStatus.COMPLETED ||
        currentTask.filePath !== path || currentTask.fileName !== name) {
        continue;
      }
      const finalFile: FinalImageFile | null = ImageExtensionFixer.fix(task);
      if (finalFile !== null) {
        acted++;
        logInfo(`ImageSweep 启动补处理: ${name}`);
        ImageExtensionFixer.afterFix(task.id, finalFile);
      }
    }
    if (acted > 0) {
      logInfo(`ImageSweep 启动补扫完成 acted=${acted}`);
    }
  }

  /**
   * r332：纠正收尾后的分流——最终文件是真 WebP 时先转 JPEG 再登记 .jpg，
   * 其余格式与 r330 一致直接登记。转换异步进行、不阻塞状态回调；转成后
   * repoint 会再发一次状态，那次 fix 看到 .jpg 直接走登记，登记本身有任务级
   * 幂等，两条路撞上也不会重复登记。转换按「任务 id + 路径」防并发与防重试：
   * 同一路径转失败过就不再转，后续状态回调直接登记原图（引擎自动移动换了
   * 路径，会以新路径重新尝试）。转换进行中又来状态回调时直接跳过——在途的
   * 那次收尾时会登记。
   * 593修复第4批C：调整 r397 的真 WebP 帧数分流（见 countWebpFrames），
   * 仅确认静态（帧数 === 1）才走 startWebpConvert；动图（帧数 > 1）、
   * 帧数未知（帧数 <= 0）或判定异常均保留原图，按原格式登记 .webp。
   */
  private static afterFix(taskId: string, finalFile: FinalImageFile): void {
    if (ImageExtensionFixer.sniffImageExt(finalFile.path) !== 'webp') {
      ImageExtensionFixer.registerInGallery(taskId, finalFile);
      return;
    }
    ImageExtensionFixer.countWebpFrames(finalFile.path)
      .then((frames: number): void => {
        if (frames === 1) {
          ImageExtensionFixer.startWebpConvert(taskId, finalFile);
          return;
        }
        if (frames > 1) {
          logInfo(`动图WebP保留原图: ${finalFile.name}（${frames} 帧），按原格式登记`);
        } else {
          logWarn(`WebP帧数未知，保留原图: ${finalFile.name}，按原格式登记`);
        }
        ImageExtensionFixer.registerInGallery(taskId, finalFile);
      })
      .catch((e: Error): void => {
        // 593修复第4批C：帧数判定异常时保留原图，避免转码丢失动画。
        logWarn(`图片帧数判定异常，保留原图按原格式登记: ${finalFile.name}，${e.message}`);
        ImageExtensionFixer.registerInGallery(taskId, finalFile);
      });
  }

  /**
   * r397：数一个 WebP 文件的帧数（动图判定用）。打开文件建 ImageSource
   * （与 convertWebpToJpeg 同款构造）调 getFrameCount；源与句柄在 finally
   * 里释放。任一步失败返回 -1（未知）——调用方按静态图走原转换流程，
   * 转换本身再失败还有保留原图的兜底，判定失败绝不丢图。
   */
  private static async countWebpFrames(filePath: string): Promise<number> {
    let file: fs.File | null = null;
    let source: image.ImageSource | null = null;
    try {
      file = fs.openSync(filePath, fs.OpenMode.READ_ONLY);
      source = image.createImageSource(file.fd);
      const frames: number = await source.getFrameCount();
      return frames;
    } catch (e) {
      return -1;
    } finally {
      if (source !== null) {
        try {
          source.release();
        } catch (e) {
          // 忽略
        }
      }
      if (file !== null) {
        try {
          fs.closeSync(file);
        } catch (e) {
          // 忽略
        }
      }
    }
  }

  /** r332 的 WebP 转 JPEG 分流本体（r397 起由 afterFix 数完帧数后调用，逻辑未动） */
  private static startWebpConvert(taskId: string, finalFile: FinalImageFile): void {
    const key: string = `${taskId}|${finalFile.path}`;
    if (ImageExtensionFixer.convertInFlight.has(key)) {
      return;
    }
    if (ImageExtensionFixer.convertFailed.has(key)) {
      ImageExtensionFixer.registerInGallery(taskId, finalFile);
      return;
    }
    ImageExtensionFixer.convertInFlight.add(key);
    ImageExtensionFixer.convertWebpToJpeg(taskId, finalFile)
      .then((jpg: FinalImageFile | null): void => {
        if (jpg !== null) {
          ImageExtensionFixer.registerInGallery(taskId, jpg);
        } else {
          ImageExtensionFixer.addBounded(ImageExtensionFixer.convertFailed, key);
          ImageExtensionFixer.registerInGallery(taskId, finalFile);
        }
      })
      .catch((e: Error): void => {
        // convertWebpToJpeg 内部已全兜底，这里只是防漏网
        ImageExtensionFixer.addBounded(ImageExtensionFixer.convertFailed, key);
        logWarn(`图片转JPEG异常，保留原图: ${finalFile.name}，${e.message}`);
        ImageExtensionFixer.registerInGallery(taskId, finalFile);
      })
      .finally((): void => {
        ImageExtensionFixer.convertInFlight.delete(key);
      });
  }

  /**
   * r332：把真 WebP 转成 JPEG（纯 ArkTS：ImageSource 解码 → PixelMap →
   * ImagePacker 以 image/jpeg、质量 92 打包）。先写临时文件、验非空才改名
   * 就位，然后删原图、走 r321 同一套 repoint 更新任务记录，成功返回 .jpg 的
   * 最终文件；目标 .jpg 已存在时照纠正流程的碰撞口径放弃转换（不覆盖别人的
   * 文件）。任一步失败：清掉临时文件、记一行失败日志、返回 null（调用方保留
   * 原图登记）。资源（PixelMap / ImageSource / ImagePacker / 文件句柄）在
   * finally 里逐个释放。r397 起本方法只会被静态 WebP 与帧数未知的 WebP 走到
   * （动图已在 afterFix 按原格式保留），createPixelMap 默认解第一帧对静态图无影响。
   */
  private static async convertWebpToJpeg(taskId: string, finalFile: FinalImageFile): Promise<FinalImageFile | null> {
    const srcPath: string = finalFile.path;
    const srcName: string = finalFile.name;
    const nameDot: number = srcName.lastIndexOf('.');
    const pathDot: number = srcPath.lastIndexOf('.');
    if (nameDot <= 0 || pathDot <= 0) {
      return null;
    }
    const jpgName: string = `${srcName.substring(0, nameDot)}.jpg`;
    const jpgPath: string = `${srcPath.substring(0, pathDot)}.jpg`;
    if (ImageExtensionFixer.claimedPaths.has(jpgPath)) {
      logInfo(`图片转JPEG跳过（目标路径已占用）: ${jpgName}`);
      return null;
    }
    let jpgExists: boolean = false;
    try {
      jpgExists = fs.accessSync(jpgPath);
    } catch (e) {
      // r751：目标状态未知（授权/IO 异常）绝不覆盖，保留原图
      logWarn(`图片转JPEG跳过（目标状态未知）: ${jpgName}，${(e as Error).message}`);
      return null;
    }
    if (jpgExists) {
      logInfo(`图片转JPEG跳过（目标已存在）: ${jpgName}`);
      return null;
    }
    ImageExtensionFixer.claimedPaths.add(jpgPath);
    // r631：转换临时文件进 image/<taskId>，验非空后 moveTo 落位成品目录
    const tmpTask: DownloadTaskInfo = new DownloadTaskInfo();
    tmpTask.id = taskId;
    tmpTask.fileName = jpgName;
    tmpTask.filePath = jpgPath;
    const tmpPath: string = `${TempDirs.taskTempDir(tmpTask)}/${jpgName}.tmpconv`;
    let srcFile: fs.File | null = null;
    let dstFile: fs.File | null = null;
    let source: image.ImageSource | null = null;
    let pixelMap: image.PixelMap | null = null;
    let packer: image.ImagePacker | null = null;
    try {
      // 593修复(7A)：213，跨 await 前记录源文件身份
      srcFile = fs.openSync(srcPath, fs.OpenMode.READ_ONLY);
      const srcStat: fs.Stat = fs.statSync(srcPath);
      const srcSize: number = srcStat.size;
      const srcMtime: number = srcStat.mtime;
      const srcIno: number = Number(srcStat.ino);
      source = image.createImageSource(srcFile.fd);
      pixelMap = await source.createPixelMap({ desiredPixelFormat: image.PixelMapFormat.RGBA_8888 });
      packer = image.createImagePacker();
      dstFile = fs.openSync(tmpPath, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      await packer.packToFile(pixelMap, dstFile.fd, { format: 'image/jpeg', quality: 92 });
      fs.closeSync(dstFile);
      dstFile = null;
      const size: number = fs.statSync(tmpPath).size;
      if (size <= 0) {
        throw new Error('转换输出为空文件');
      }
      // r692子任务C C-H19：异步转换期间目标可能已被创建，落位前再次确认不存在，避免覆盖。
      if (fs.accessSync(jpgPath)) {
        logInfo(`图片转JPEG跳过（转换期间目标已存在）: ${jpgName}`);
        fs.unlinkSync(tmpPath);
        return null;
      }
      TempDirs.moveTo(tmpPath, jpgPath);
      // r692子任务C C-H19：落位后记录本轮产物身份，供未提交时清理复核。
      const jpgStat: fs.Stat = fs.statSync(jpgPath);
      const jpgSize: number = jpgStat.size;
      const jpgMtime: number = jpgStat.mtime;
      const jpgIno: number = Number(jpgStat.ino);
      // 593修复(7A)：213，提交前复核任务当前路径及源文件身份
      let committed: boolean = false;
      try {
        const engine: DownloadEngine = DownloadEngine.getInstance();
        const currentTask: DownloadTaskInfo | undefined = engine.getTask(taskId);
        if (!currentTask || currentTask.filePath !== srcPath) {
          logWarn(`图片转JPEG取消提交，任务不存在或路径已变化: ${srcName}`);
          return null;
        }
        let currentStat: fs.Stat | null = null;
        try {
          currentStat = fs.statSync(srcPath);
        } catch (e) {
          currentStat = null;
        }
        if (currentStat === null || Number(currentStat.ino) !== srcIno ||
          currentStat.size !== srcSize || currentStat.mtime !== srcMtime) {
          logWarn(`图片转JPEG取消提交，源文件身份不可确认或已变化: ${srcName}`);
          return null;
        }
        // 593修复(7A)：214，等待任务改指完成，复核实际生效后才允许删除原图
        try {
          await engine.repointTaskFile(taskId, jpgPath);
        } catch (e) {
          logWarn(`图片转JPEG后更新任务记录失败: ${(e as Error).message}`);
          // r691分组D(71)：改指先更新内存再落库，抛错后不能凭内存路径判定提交成功。
          // r692子任务C C-H20：仅回滚仍指向本轮产物的任务，不重复回滚或覆盖并发移动后的路径。
          const failedTask: DownloadTaskInfo | undefined = engine.getTask(taskId);
          if (failedTask && failedTask.filePath === jpgPath) {
            try {
              await engine.repointTaskFile(taskId, srcPath);
            } catch (rollbackErr) {
              logWarn(`图片转JPEG任务改指回滚失败，保留原图: ${srcName}，${(rollbackErr as Error).message}`);
            }
          } else if (!failedTask || failedTask.filePath !== srcPath) {
            logWarn(`图片转JPEG任务不存在或路径已变化，跳过回滚: ${srcName}`);
          }
          return null;
        }
        const updatedTask: DownloadTaskInfo | undefined = engine.getTask(taskId);
        if (!updatedTask || updatedTask.filePath !== jpgPath) {
          logWarn(`图片转JPEG任务改指未生效，保留原图: ${srcName}`);
          return null;
        }
        committed = true;
      } finally {
        // 593修复(7A)：213/214，提交未生效时清理新生成的 jpg，绝不删除原图
        if (!committed) {
          try {
            if (fs.accessSync(jpgPath)) {
              // r692子任务C C-H19：仅清理身份仍匹配且任务不再指向的本轮产物。
              const cleanupStat: fs.Stat = fs.statSync(jpgPath);
              const cleanupTask: DownloadTaskInfo | undefined = DownloadEngine.getInstance().getTask(taskId);
              if (Number(cleanupStat.ino) !== jpgIno || cleanupStat.size !== jpgSize ||
                cleanupStat.mtime !== jpgMtime) {
                logWarn(`图片转JPEG回滚时目标文件已变化，跳过删除: ${jpgName}`);
              } else if (cleanupTask && cleanupTask.filePath === jpgPath) {
                logWarn(`图片转JPEG回滚后任务仍指向目标文件，跳过删除: ${jpgName}`);
              } else {
                fs.unlinkSync(jpgPath);
              }
            }
          } catch (e) {
            logWarn(`图片转JPEG回滚清理失败: ${jpgName}，${(e as Error).message}`);
          }
        }
      }
      // 593修复(7A)：214，跨 repoint await 后再次核对源身份，避免误删被替换的原图
      try {
        const finalSrcStat: fs.Stat = fs.statSync(srcPath);
        // r692子任务C C-H21：删除原图前同时复核任务改指、源文件身份及 WebP 魔数。
        const finalTask: DownloadTaskInfo | undefined = DownloadEngine.getInstance().getTask(taskId);
        const finalJpgStat: fs.Stat = fs.statSync(jpgPath);
        if (finalTask && finalTask.filePath === jpgPath &&
          Number(finalSrcStat.ino) === srcIno &&
          finalSrcStat.size === srcSize && finalSrcStat.mtime === srcMtime &&
          Number(finalJpgStat.ino) === jpgIno && finalJpgStat.size === jpgSize &&
          finalJpgStat.mtime === jpgMtime &&
          ImageExtensionFixer.sniffImageExt(srcPath) === 'webp') {
          fs.unlinkSync(srcPath);
        } else {
          logWarn(`图片转JPEG后任务或源、目标文件已变化，跳过删除: ${srcName}`);
        }
      } catch (e) {
        logWarn(`图片转JPEG后删除原图失败: ${srcName}，${(e as Error).message}`);
      }
      logInfo(`图片已转JPEG: ${jpgName}（${size} 字节）`);
      const converted: FinalImageFile = { path: jpgPath, name: jpgName };
      return converted;
    } catch (e) {
      const msg: string = (e as Error).message;
      logWarn(`图片转JPEG失败，保留原图: ${srcName} ${msg.length > 80 ? msg.substring(0, 80) : msg}`);
      try {
        if (fs.accessSync(tmpPath)) {
          fs.unlinkSync(tmpPath);
        }
      } catch (err) {
        logWarn(`图片转换临时清理失败: ${jpgName}，${(err as Error).message}`);
      }
      return null;
    } finally {
      ImageExtensionFixer.claimedPaths.delete(jpgPath);
      // r631：转换结束（成功已落位/失败已删 tmp）清 image/<taskId> 临时
      TempDirs.cleanupTaskTemp(tmpTask, '图片转换完成');
      if (pixelMap !== null) {
        try {
          await pixelMap.release();
        } catch (e) {
          // 忽略
        }
      }
      if (packer !== null) {
        try {
          await packer.release();
        } catch (e) {
          // 忽略
        }
      }
      if (source !== null) {
        try {
          source.release();
        } catch (e) {
          // 忽略
        }
      }
      if (dstFile !== null) {
        try {
          fs.closeSync(dstFile);
        } catch (e) {
          // 忽略
        }
      }
      if (srcFile !== null) {
        try {
          fs.closeSync(srcFile);
        } catch (e) {
          // 忽略
        }
      }
    }
  }

  /**
   * r330：把纠正后的最终图片登记进相册（异步 best-effort，不阻塞状态回调）。
   * 593修复(6A): 成功才置幂等；在途时暂存最新请求，当前登记失败后补登记。
   */
  private static registerInGallery(taskId: string, finalFile: FinalImageFile): void {
    // r751：图片正本收敛统一走引擎 collapseMediaById（自动移动到公共
    // Download + 相册登记 + 只留一份），本类不再自维护登记幂等/在途表；
    // galleryDone/galleryInFlight/galleryPending 字段保留兼容旧状态。
    DownloadEngine.getInstance().collapseMediaById(taskId).catch((e: Error): void => {
      logWarn(`图片正本收敛沙箱失败: ${finalFile.name}，${e.message}`);
    });
  }

  /** 读文件头 12 字节按魔数认真实扩展名；认不出返回 '' */
  private static sniffImageExt(filePath: string): string {
    let file: fs.File | null = null;
    try {
      file = fs.openSync(filePath, fs.OpenMode.READ_ONLY);
      const buf: ArrayBuffer = new ArrayBuffer(12);
      const read: number = fs.readSync(file.fd, buf, { offset: 0, length: 12 });
      const b: Uint8Array = new Uint8Array(buf);
      // JPEG: FF D8 FF
      if (read >= 3 && b[0] === 0xFF && b[1] === 0xD8 && b[2] === 0xFF) {
        return 'jpg';
      }
      // PNG: 89 50 4E 47 0D 0A 1A 0A
      if (read >= 8 && b[0] === 0x89 && b[1] === 0x50 && b[2] === 0x4E && b[3] === 0x47 &&
        b[4] === 0x0D && b[5] === 0x0A && b[6] === 0x1A && b[7] === 0x0A) {
        return 'png';
      }
      // WebP: "RIFF" .... "WEBP"
      if (read >= 12 && b[0] === 0x52 && b[1] === 0x49 && b[2] === 0x46 && b[3] === 0x46 &&
        b[8] === 0x57 && b[9] === 0x45 && b[10] === 0x42 && b[11] === 0x50) {
        return 'webp';
      }
      // GIF: "GIF8"
      if (read >= 4 && b[0] === 0x47 && b[1] === 0x49 && b[2] === 0x46 && b[3] === 0x38) {
        return 'gif';
      }
      // AVIF: bytes 4..8 = "ftyp"，品牌 bytes 8..12 = "avif" / "avis"
      if (read >= 12 && b[4] === 0x66 && b[5] === 0x74 && b[6] === 0x79 && b[7] === 0x70 &&
        b[8] === 0x61 && b[9] === 0x76 && b[10] === 0x69 && (b[11] === 0x66 || b[11] === 0x73)) {
        return 'avif';
      }
      return '';
    } catch (e) {
      // 读不到文件头：静默 no-op（调用方还有一层兜底日志口径，这里不刷屏）
      return '';
    } finally {
      if (file !== null) {
        try {
          fs.closeSync(file);
        } catch (e) {
          // 忽略
        }
      }
    }
  }

  /**
   * 对一个已完成任务做扩展名纠正（同步完成改名，任务记录经 repoint 同步更新内存后再异步落库）。
   * 返回纠正后的最终文件（供 r330 登记相册）；不归图片流程管（非图片扩展名 /
   * 文件不存在 / 魔数认不出是已知图片格式）时返回 null——与改名前口径一致，
   * 这些情况改名与登记都不做。
   */
  private static fix(task: DownloadTaskInfo): FinalImageFile | null {
    if (ImageExtensionFixer.fixing.has(task.id)) {
      return null;
    }
    const oldPath: string = task.filePath;
    const oldName: string = task.fileName;
    if (!oldPath || !oldName) {
      return null;
    }
    const dot: number = oldName.lastIndexOf('.');
    if (dot <= 0) {
      return null;
    }
    const curExt: string = oldName.substring(dot + 1).toLowerCase();
    if (!ImageExtensionFixer.IMAGE_EXTS.includes(curExt)) {
      return null;
    }
    ImageExtensionFixer.fixing.add(task.id);
    try {
      let exists: boolean = false;
      try {
        exists = fs.accessSync(oldPath);
      } catch (e) {
        exists = false;
      }
      if (!exists) {
        return null;
      }
      const trueExt: string = ImageExtensionFixer.sniffImageExt(oldPath);
      if (trueExt.length === 0) {
        return null;
      }
      const asIs: FinalImageFile = { path: oldPath, name: oldName };
      // .jpg 与 .jpeg 视为同一格式
      const normalizedCur: string = curExt === 'jpeg' ? 'jpg' : curExt;
      if (trueExt === normalizedCur) {
        return asIs;
      }
      const pathDot: number = oldPath.lastIndexOf('.');
      if (pathDot <= 0) {
        return asIs;
      }
      const newPath: string = `${oldPath.substring(0, pathDot)}.${trueExt}`;
      const newName: string = `${oldName.substring(0, dot)}.${trueExt}`;
      if (ImageExtensionFixer.claimedPaths.has(newPath)) {
        logInfo(`ImageRename 跳过（目标路径已占用）: ${oldName} -> ${newName}`);
        return asIs;
      }
      let targetExists: boolean = false;
      try {
        targetExists = fs.accessSync(newPath);
      } catch (e) {
        logWarn(`ImageRename 跳过（目标状态未知）: ${oldName} -> ${newName}，${(e as Error).message}`);
        return asIs;
      }
      if (targetExists) {
        logInfo(`ImageRename 跳过（目标已存在）: ${oldName} -> ${newName}`);
        return asIs;
      }
      ImageExtensionFixer.claimedPaths.add(newPath);
      let renamedStat: fs.Stat | null = null;
      try {
        fs.renameSync(oldPath, newPath);
        try {
          renamedStat = fs.statSync(newPath);
        } catch (e) {
          renamedStat = null;
        }
      } finally {
        ImageExtensionFixer.claimedPaths.delete(newPath);
      }
      logInfo(`ImageRename ${oldName} -> ${newName}`);
      if (renamedStat === null) {
        logWarn(`ImageRename 无法取得改名产物身份: ${newName}`);
      }
      // repoint 同步更新引擎内存里的 filePath/fileName（其首个 await 之前完成），
      // 随后异步落库并再发一次状态；那次监听重入时扩展名已对上，no-op。
      DownloadEngine.getInstance().repointTaskFile(task.id, newPath).catch((e: Error) => {
        logWarn(`ImageRename 后更新任务记录失败: ${e.message}`);
        // r692子任务C C-H22：复核内存改指结果，已生效时仅重试一次落库。
        const engine: DownloadEngine = DownloadEngine.getInstance();
        const currentTask: DownloadTaskInfo | undefined = engine.getTask(task.id);
        if (currentTask && currentTask.filePath === newPath) {
          // r751：重试落库前复核改名产物身份，复核不过只记日志不回退文件。
          try {
            if (renamedStat === null || !fs.accessSync(newPath) ||
              fs.statSync(newPath).ino !== renamedStat.ino) {
              logWarn(`ImageRename 产物复核失败: ${newName}`);
            }
          } catch (verifyErr) {
            logWarn(`ImageRename 产物复核失败: ${newName}，${(verifyErr as Error).message}`);
          }
          // r692子任务C C-H22：同路径改指会早退，改用登记主产物指纹触发整任务落库。
          engine.recordTaskArtifact(task.id, newPath, 'primary').catch((retryErr: Error) => {
            logWarn(`ImageRename 重试落库失败，记录与文件不一致: ${newName}，${retryErr.message}`);
          });
        } else if (currentTask && currentTask.filePath === oldPath) {
          // r751：改指未生效时仅在产物身份仍可确认、旧路径空闲时安全回退；
          // 身份对不上绝不碰文件（可能已被替换/复用）。
          try {
            let identityOk: boolean = false;
            if (renamedStat !== null && fs.accessSync(newPath)) {
              const nowStat: fs.Stat = fs.statSync(newPath);
              identityOk = nowStat.ino === renamedStat.ino &&
                nowStat.size === renamedStat.size && nowStat.mtime === renamedStat.mtime;
            }
            if (!identityOk) {
              logWarn(`ImageRename 产物身份无法确认，跳过重新登记: ${newName}`);
              logWarn(`ImageRename 无法保证安全回退，保留新文件: ${newName}`);
            } else if (!fs.accessSync(oldPath)) {
              fs.renameSync(newPath, oldPath);
            } else {
              logWarn(`ImageRename 无法保证安全回退，保留新文件: ${newName}`);
            }
          } catch (rollbackErr) {
            logWarn(`ImageRename 安全回退失败: ${newName}，${(rollbackErr as Error).message}`);
          }
        } else {
          // r692子任务C C-H22：任务已移除或并发改指到其他路径，不再碰文件。
          logWarn(`ImageRename 任务不存在或路径已变化，跳过回退: ${oldName} -> ${newName}`);
        }
      });
      const renamed: FinalImageFile = { path: newPath, name: newName };
      return renamed;
    } catch (e) {
      logWarn(`ImageRename 失败: ${oldName}，${(e as Error).message}`);
      // 改名失败文件多半还在原地，原路径仍可登记（登记前还会再查存在性）
      let stillThere: boolean = false;
      try {
        stillThere = fs.accessSync(oldPath);
      } catch (err) {
        stillThere = false;
      }
      const fallback: FinalImageFile = { path: oldPath, name: oldName };
      return stillThere ? fallback : null;
    } finally {
      ImageExtensionFixer.fixing.delete(task.id);
    }
  }
}
