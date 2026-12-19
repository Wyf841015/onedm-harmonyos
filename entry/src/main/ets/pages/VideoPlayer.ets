/**
 * 内置视频播放器（r295 新增，原创实现）。
 * 从首页任务卡 / 文件页 / 任务详情打开视频时进来（参数 filePath + fileName），
 * 不再走系统预览/外部应用：黑色沉浸页 + ArkUI Video，自定义控制层。
 * - 长按快进/快退：右半屏长按 = 2 倍速播放（抬手恢复用户选定的基础倍速）；左半屏
 *   长按 = 每 300ms 回退 5 秒（SDK 没有反向播放，用间隔定位实现）。单击切换控制层显隐。
 * - 横屏/竖屏：全屏按钮 = 本页自身旋转（setPreferredOrientation LANDSCAPE，见 r298），
 *   退出横屏回 PORTRAIT。横屏时按返回先退横屏、不弹页（宿主目标页 onBackPressed 读
 *   AppStorage 标志 'videoPlayerFullscreen'，发 'videoPlayerExitFs' 信号，与 r291
 *   FileDetails 同规则）。
 * - 源：先喂 MediaHelper.toDocumentUri 的文档 URI 形式（与系统预览同路）；报错先换
 *   原始路径重试一次；再报错落 MediaHelper.openPublicFile 系统打开，绝不卡在黑页。
 * r296 界面按用户给的参考播放器截图改版：
 * - 顶栏：左 ✕ 关闭（全屏时先退全屏再退页）、中间文件名真居中、右侧留空
 *   （参考图右侧的选集/画中画是流媒体功能，本地文件做不了，不仿造假按钮）。
 * - 左中锁屏钮：点开锁定后顶/底栏全隐、只剩半透明闭锁图标，画面点按与长按手势
 *   全部失效；再点解锁恢复。
 * - 进度行独立成行：左当前时间 + 进度条 + 右总时长（两端时间标签）。
 * - 底栏控制行：左倍速钮（点按循环 1.0/1.25/1.5/2.0/0.75，长按快进松手也回到这个
 *   基础倍速）；中间簇 = 快退 15 秒 / 上一个 / 播放暂停（加大）/ 下一个 / 快进 15 秒；
 *   右全屏。上/下一个来自 PlayerQueue（入口页写入的队列）：队列只有一条时不渲染，
 *   到头/到尾时置灰禁用（真实禁用态，不是假按钮）。字幕/音轨/清晰度等流媒体功能不仿造。
 * r297 布局修复：@Builder 根节点上的 .align() 不生效（顶/底栏与锁钮全落到 Stack 默认的
 *   居中位置，用户真机截图证实）。改为 build() 里一条全屏覆盖 Column（顶栏 / layoutWeight
 *   中段行放锁钮 / 底栏，SpaceBetween），三栏不再靠 .align() 定位；覆盖层整体
 *   HitTestMode.Transparent——容器与子节点响应命中测试但不拦截兄弟节点（SDK 声明语义），
 *   栏的空白处与中段行的触摸穿透到下面的手势层，按钮/进度条/锁钮照常可点。
 * r298：横屏不再进系统全屏视频层（系统全屏接口进的那层不归本页覆盖层布局管，横屏
 *   布局与竖屏不一致的风险自 r295 起存在；用户指令「横屏也按这个布局做」）。全屏钮改为
 *   让整页旋转：isFullscreen 语义变为「横屏模式」标志，进/出横屏在本页 enter/exit 里同步
 *   写 AppStorage 'videoPlayerFullscreen' 并 setPreferredOrientation，100%×100% 的页面与
 *   覆盖 Column 按横屏尺寸自动重排——横竖屏同一套布局。宿主返回手势契约不变。
 * r299 两项用户指令：
 * - 关闭钮字形换官方填充版 xmark_circle_fill（鸿蒙符号库，sysResource 锚定核实存在，
 *   id 125831489；线条版 xmark 为 125831487）。同批全量核查播放器其余图标钮：
 *   锁换 lock_fill（125832253）/ lock_open_fill（125832250）；播放/暂停 play_fill、
 *   上/下一个 backward_end_fill / forward_end_fill 本就是填充版，不动；±15 秒的
 *   gobackward_15 / goforward_15 全家族（10/15/30）无 _fill 变体，全屏箭头
 *   arrow_up_left_and_arrow_down_right / arrow_down_right_and_arrow_up_left 无 _fill
 *   变体（仅有一个 _square 异义字形），均保留线条版。
 * - 控制层沉浸光感：双树 SDK 复查结论——HDS 的 SystemMaterialParams 只被
 *   TitleBarStyleOptions（导航标题栏）与 HdsTabsFloatingStyle（页签浮动栏）两个宿主
 *   选项消费，没有任意组件级入口；HdsVisualComponent 唯一场景是双边流光动画特效，
 *   不是背景材质，不适用。ArkUI（openharmony 树）有真正的组件级 API：
 *   CommonMethod.systemMaterial() + uiMaterial.ImmersiveMaterial（@ohos.arkui.uiMaterial，
 *   API 26 起），本应用已由 Theme.material() 统一封装（厚度跟设置）。但按官方 FAQ 与
 *   本项目真机经验（见 Theme.materialDiagnostic），材质只在宿主面渲染（导航标题栏 /
 *   底部页签栏 / 弹窗菜单 / Slider 等默认启用组件），普通页面内容区设了也是空操作。
 *   本页是普通内容区（标题栏已隐藏），故四处表面（顶栏 / 底栏 / 锁钮 / 长按提示片）
 *   按全应用控制面同款三件套接线：systemMaterial(Theme.material()) + 原深色玻璃底 +
 *   backgroundBlurStyle(Thin) 磨砂兜底——系统渲染材质处是真材质，其余是磨砂玻璃，
 *   不宣称整页都是真沉浸材质。
 * r300：用户看过 r299 横屏实机后指令「上下的磨砂背景去掉、直接透明」——顶栏 / 底栏 /
 *   锁钮的背景三件套（底色 + systemMaterial + 磨砂）已全撤，三栏全透明、控件直接浮在
 *   视频上；中央长按提示片不是栏，保留其深色圆角底（含材质三件套）。同批关闭钮按用户
 *   要求稍放大：钮 40×40 → 46×46、字形 24 → 28。r299 的材质调查结论（见上）仍成立，
 *   只是栏面按用户选择不再接线。
 * r302 两处用户反馈修复：
 * - 锁钮点击上下跳动（用户录屏）：锁钮原在覆盖 Column 的中段行里，锁定后顶/底栏消失、
 *   中段行涨到全高、锁钮被重新居中。改为锁钮独立成层——根 Stack 里一条全屏 Row
 *   （排在覆盖 Column 之后）垂直居中放锁钮，位置只由屏幕高度决定，与栏显隐无关。
 *   覆盖 Column 相应删掉中段行，只剩顶/底栏 SpaceBetween。
 * - ✕ 改为一点直接退页（r296 的横屏两段式关闭被用户否掉）；方向恢复由
 *   aboutToDisappear 兜底。返回手势在横屏仍先退横屏，不在此列。
 * r303：r302 的立即退页在横屏下会露出主界面横屏、再转回竖屏（旋转动画演在主界面上，
 *   用户报「退出完应该直接就是竖屏」）。改为 ✕ 在横屏时先在本页（近全黑）把方向转回
 *   竖屏、等 setPreferredOrientation 落定后再 pop——旋转只发生在本页，主界面出现时
 *   已是竖屏、无旋转动画。竖屏点 ✕ 仍立即退页；closing 防重入；方向恢复超时/失败
 *   照常退页，aboutToDisappear 兜底不变。
 */
import promptAction from '@ohos.promptAction';
import common from '@ohos.app.ability.common';
import window from '@ohos.window';
import { MediaHelper } from '../services/MediaHelper';
import { NavStore } from '../services/NavStore';
import { PlayerQueue, PlayerQueueItem } from '../services/PlayerQueue';
import { Theme } from '../services/Theme';
import { PlaybackProgressStore, PlaybackProgressEntry } from '../services/PlaybackProgressStore';
import { logInfo } from '../utils/Logger';

/** 倍速档位（点按循环）：currentProgressRate 数值形式，1.5 自 API 22 起支持（本项目 API 26） */
const RATE_VALUES: number[] = [1.0, 1.25, 1.5, 2.0, 0.75];
const RATE_LABELS: string[] = ['1.0', '1.25', '1.5', '2.0', '0.75'];

@Component
export struct VideoPlayer {
  /** 宿主传入的文件路径（原 router 参数 filePath） */
  @Prop filePathParam: string = '';
  /** 宿主传入的文件名（标题显示用） */
  @Prop fileNameParam: string = '';
  @State filePath: string = '';
  @State fileName: string = '';
  /** 当前喂给 Video 的源：先文档 URI，报错后换原始路径 */
  @State src: string = '';
  @State duration: number = 0;
  @State currentTime: number = 0;
  @State playing: boolean = false;
  @State controlsVisible: boolean = true;
  /** 实际播放倍速（状态绑定 currentProgressRate）：常态 = 用户选定的基础倍速，长按右半屏时临时 2 倍速 */
  @State rate: number = 1.0;
  /** 用户选定的基础倍速档位下标（底栏倍速钮点按循环，长按快进松手恢复到这一档） */
  @State rateIndex: number = 0;
  /** 是否横屏模式（r298 起不再进系统全屏层，本标志只代表本页已旋转到横屏） */
  @State isFullscreen: boolean = false;
  /** r303：✕ 关闭进行中（等方向恢复落定再退页期间防重入，避免双 pop） */
  @State closing: boolean = false;
  /** r296：锁屏状态（锁定后只剩锁图标，栏与手势全失效） */
  @State locked: boolean = false;
  /** r296：播放队列（aboutToAppear 从 PlayerQueue 认领）与当前位置 */
  @State queue: PlayerQueueItem[] = [];
  @State queueIndex: number = -1;
  /** 长按快进/快退的中央提示（'' 不显示） */
  @State indicator: string = '';
  /** 退出横屏信号（宿主 onBackPressed 在横屏模式时自增 'videoPlayerExitFs' 并消费返回手势，本页收到后退出横屏） */
  @StorageProp('videoPlayerExitFs') @Watch('onExitFsSignal') exitFsSignal: number = 0;
  /** 状态栏高度（顶栏避让用，与其他页同款） */
  @StorageProp('topInsetVp') topInsetVp: number = 48;

  private controller: VideoController = new VideoController();
  /** 控制层自动隐藏计时器 */
  private hideTimer: number = -1;
  /** 长按快退的间隔定位计时器 */
  private rwTimer: number = -1;
  private ffActive: boolean = false;
  private rwActive: boolean = false;
  /** 用户正在拖进度条时，onUpdate 不覆盖显示时间 */
  private scrubbing: boolean = false;
  /** r630：源候选链——收敛后 filePath 可能是媒体库沙箱路径，逐个候选试到能播为止；
   *  全失败才走系统打开。候选见 buildSrcCandidates。 */
  private srcCandidates: string[] = [];
  private srcCandidateIndex: number = 0;
  private fellBack: boolean = false;
  /** r619 断点续播：待恢复位置（秒，-1 无）；prepared 后 seek 并清 */
  private pendingRestoreSec: number = -1;
  private restoreApplied: boolean = false;
  private lastSaveAt: number = 0;

  aboutToAppear(): void {
    this.filePath = this.filePathParam;
    this.fileName = this.fileNameParam.length > 0 ? this.fileNameParam :
      (this.filePath.split('/').pop() ?? '');
    this.srcCandidates = this.buildSrcCandidates(this.filePath);
    this.srcCandidateIndex = 0;
    this.src = this.srcCandidates[0];
    // r296：认领入口页写入的队列；认领不到（队列为空/换了入口）就退化为单条
    const held: PlayerQueueItem[] = PlayerQueue.get();
    const idx: number = held.findIndex((it: PlayerQueueItem) => it.filePath === this.filePath);
    if (idx >= 0) {
      this.queue = held;
      this.queueIndex = idx;
    } else {
      this.queue = [{ filePath: this.filePath, fileName: this.fileName }];
      this.queueIndex = 0;
    }
    AppStorage.setOrCreate<boolean>('videoPlayerFullscreen', false);
    this.armHideTimer();
    this.loadProgress();
  }

  /** r619：载入续播记录（异步，prepared 前到则恢复；迟到且已开播不久也可补 seek） */
  private loadProgress(): void {
    this.pendingRestoreSec = -1;
    this.restoreApplied = false;
    const path: string = this.filePath;
    PlaybackProgressStore.getInstance().init(getContext(this)).then(() => {
      if (this.filePath !== path || this.restoreApplied) {
        return;
      }
      const e: PlaybackProgressEntry | null = PlaybackProgressStore.getInstance().lookup(path);
      if (e && e.positionMs > 5000) {
        this.pendingRestoreSec = e.positionMs / 1000;
        this.maybeRestore();
      }
    }).catch(() => {
      // 无记录/异常从头播
    });
  }

  /** r619：prepared 后恢复。距尾 <5s 或 >97% 或时长 <30s 视为看完清记录不恢复 */
  private maybeRestore(): void {
    if (this.restoreApplied || this.pendingRestoreSec < 0 || this.duration <= 0) {
      return;
    }
    const pos: number = this.pendingRestoreSec;
    this.pendingRestoreSec = -1;
    this.restoreApplied = true;
    if (this.duration < 30 || pos < 5 || pos >= this.duration - 5 || pos / this.duration > 0.97) {
      PlaybackProgressStore.getInstance().clear(this.filePath);
      logInfo(`播放进度：记录已接近结尾/无效，不恢复（${Math.floor(pos)}s/${Math.floor(this.duration)}s）`);
      return;
    }
    if (this.currentTime > 10) {
      return;
    }
    this.currentTime = pos;
    this.controller.setCurrentTime(pos, SeekMode.Accurate);
    logInfo(`播放进度：已恢复到 ${this.fmt(pos)} / ${this.fmt(this.duration)}`);
    promptAction.showToast({ message: `已恢复到 ${this.fmt(pos)}` });
  }

  /** r619：保存进度（节流由调用方控制）。接近结尾/过短清记录 */
  private saveProgress(force: boolean): void {
    if (this.duration < 30) {
      return;
    }
    if (this.currentTime < 5) {
      // r751：强制保存（退出/暂停/切集）时已回退到开头，清旧续播记录，
      // 下次不再跳回此前位置；非强制的节流保存不误清（初始化阶段）
      if (force) {
        PlaybackProgressStore.getInstance().clear(this.filePath);
      }
      return;
    }
    const now: number = Date.now();
    if (!force && now - this.lastSaveAt < 4000) {
      return;
    }
    this.lastSaveAt = now;
    if (this.currentTime >= this.duration - 5 || this.currentTime / this.duration > 0.97) {
      PlaybackProgressStore.getInstance().clear(this.filePath);
      return;
    }
    PlaybackProgressStore.getInstance().save(this.filePath,
      Math.floor(this.currentTime * 1000), Math.floor(this.duration * 1000));
  }

  aboutToDisappear(): void {
    this.closing = false;
    AppStorage.setOrCreate<boolean>('videoPlayerClosing', false);
    this.saveProgress(true);
    this.clearHideTimer();
    this.stopRewind();
    try {
      this.controller.stop();
    } catch (e) {
      // 已销毁等情况忽略
    }
    this.setOrientation(window.Orientation.PORTRAIT);
    AppStorage.setOrCreate<boolean>('videoPlayerFullscreen', false);
  }

  /** 宿主发来退出横屏信号（横屏时按了返回）：退出横屏，不弹页 */
  private onExitFsSignal(): void {
    if (this.isFullscreen) {
      this.exitFullscreen();
    }
  }

  private async setOrientation(o: window.Orientation): Promise<void> {
    try {
      const win: window.Window = await window.getLastWindow(getContext(this));
      await win.setPreferredOrientation(o);
    } catch (e) {
      // 方向设置失败不挡播放
    }
  }

  // ---------------- 控制层显隐 ----------------

  private clearHideTimer(): void {
    if (this.hideTimer >= 0) {
      clearTimeout(this.hideTimer);
      this.hideTimer = -1;
    }
  }

  /** 播放中且控制层可见时，3.5 秒后自动隐藏；暂停时常驻；锁定后不计时（栏本来就是隐的） */
  private armHideTimer(): void {
    this.clearHideTimer();
    if (this.locked) {
      return;
    }
    if (this.controlsVisible && this.playing) {
      this.hideTimer = setTimeout(() => {
        this.controlsVisible = false;
        this.hideTimer = -1;
      }, 3500);
    }
  }

  private toggleControls(): void {
    if (this.locked) {
      return;
    }
    this.controlsVisible = !this.controlsVisible;
    this.armHideTimer();
  }

  /** 任意交互后重置自动隐藏计时 */
  private pokeControls(): void {
    if (this.locked) {
      return;
    }
    if (!this.controlsVisible) {
      this.controlsVisible = true;
    }
    this.armHideTimer();
  }

  // ---------------- 播放控制 ----------------

  private togglePlay(): void {
    if (this.playing) {
      this.controller.pause();
    } else {
      this.controller.start();
    }
    this.pokeControls();
  }

  /** 定点定位（±15 秒钮与长按快退共用）：夹在 [0, duration] 内 */
  private seekTo(t: number): void {
    let target: number = t;
    if (target < 0) {
      target = 0;
    }
    if (this.duration > 0 && target > this.duration) {
      target = this.duration;
    }
    this.currentTime = target;
    this.controller.setCurrentTime(target, SeekMode.Accurate);
    // 长按快退每 300ms 一次 seek：走节流保存，松手 stopRewind 再 flush
    this.saveProgress(false);
  }

  private seekBy(delta: number): void {
    this.seekTo(this.currentTime + delta);
    this.pokeControls();
  }

  /** 倍速钮：点按循环档位；长按快进进行中先只记档位，松手恢复时按新档位生效 */
  private cycleRate(): void {
    this.rateIndex = (this.rateIndex + 1) % RATE_VALUES.length;
    this.applyRate();
    this.pokeControls();
  }

  /** 实际倍速 = 长按快进中临时 2 倍速，否则用户选定的基础倍速 */
  private applyRate(): void {
    this.rate = this.ffActive ? 2.0 : RATE_VALUES[this.rateIndex];
  }

  /** r298：进横屏——本页自身旋转，不进系统全屏层；同步写宿主返回手势用的 AppStorage 标志 */
  private enterFullscreen(): void {
    this.isFullscreen = true;
    AppStorage.setOrCreate<boolean>('videoPlayerFullscreen', true);
    this.setOrientation(window.Orientation.LANDSCAPE);
    this.pokeControls();
  }

  /** r298：退横屏回竖屏；同步清 AppStorage 标志 */
  private exitFullscreen(): void {
    this.isFullscreen = false;
    AppStorage.setOrCreate<boolean>('videoPlayerFullscreen', false);
    this.setOrientation(window.Orientation.PORTRAIT);
    this.pokeControls();
  }

  private toggleFullscreen(): void {
    if (this.isFullscreen) {
      this.exitFullscreen();
    } else {
      this.enterFullscreen();
    }
  }

  /** r302：顶栏 ✕ 一点直接退页（r296 的「横屏先退横屏、400ms 后再退页」两段式被用户否掉）。
   * r303：横屏时不能 pop 先行——方向恢复与退页转场赛跑，主界面会先以横屏出现再转回竖屏。
   * 改为先清宿主标志，再在本页等 setPreferredOrientation(PORTRAIT)（与 exitFullscreen 同一调用）
   * 落定后才 pop 一次：旋转只在本页（近全黑）完成，主界面落地即竖屏。600ms 超时兜底，
   * 方向恢复失败也照常退页；aboutToDisappear 的无条件恢复仍是最后兜底。
   * 注意：这只改 ✕ 的行为；系统返回手势在横屏时仍先退横屏（宿主 onBackPressed 契约不变）。 */
  private async closePlayer(): Promise<void> {
    if (this.closing) {
      return;
    }
    this.closing = true;
    // r751：关闭中标志供宿主 onBackPressed 消费返回，避免等待方向恢复
    // 期间系统返回再弹一页（与下方 pop 双重退栈）
    AppStorage.setOrCreate<boolean>('videoPlayerClosing', true);
    AppStorage.setOrCreate<boolean>('videoPlayerFullscreen', false);
    if (this.isFullscreen) {
      this.isFullscreen = false;
      const timeout: Promise<void> = new Promise<void>((resolve: () => void): void => {
        setTimeout((): void => { resolve(); }, 600);
      });
      try {
        await Promise.race<void>([this.setOrientation(window.Orientation.PORTRAIT), timeout]);
      } catch (e) {
        // 方向恢复异常不挡退页（aboutToDisappear 再兜底）
      }
    }
    NavStore.pop();
    AppStorage.setOrCreate<boolean>('videoPlayerClosing', false);
  }

  /** r296：锁屏切换。锁定：停掉进行中的长按快进/快退与隐藏计时（栏由渲染条件全隐）；解锁：控制层重现并重新计时 */
  private toggleLock(): void {
    this.locked = !this.locked;
    if (this.locked) {
      this.stopFastForward();
      this.stopRewind();
      this.clearHideTimer();
    } else {
      this.controlsVisible = true;
      this.armHideTimer();
    }
  }

  /** r296：上/下一个：换源重走同一条回退链，全屏/方向状态不动，自动开播 */
  private switchTo(index: number): void {
    if (index < 0 || index >= this.queue.length || index === this.queueIndex) {
      return;
    }
    this.saveProgress(true);
    this.stopFastForward();
    this.stopRewind();
    this.queueIndex = index;
    const item: PlayerQueueItem = this.queue[index];
    this.filePath = item.filePath;
    this.fileName = item.fileName;
    this.duration = 0;
    this.currentTime = 0;
    this.srcCandidates = this.buildSrcCandidates(item.filePath);
    this.srcCandidateIndex = 0;
    this.fellBack = false;
    this.src = this.srcCandidates[0];
    this.pokeControls();
    this.loadProgress();
  }

  /**
   * r630：按路径形态构造源候选链。收敛后的正本是媒体库沙箱路径，Video 组件
   * 直接喂它常常报 "Video source fd is invalid"（社区实证），故把最可能成功的
   * 文件管理器文档 URI 放首位，媒体库 file://media URI 次之，原始路径再次。
   * 普通公共目录/沙箱路径维持原有顺序（文档 URI → 原始路径），行为不变。
   */
  private buildSrcCandidates(path: string): string[] {
    const list: string[] = [];
    const mediaPrefix: string = '/data/storage/el2/media/';
    if (path.startsWith(mediaPrefix)) {
      // 媒体库沙箱路径：转成 file://media/... 资产 URI（媒体库标准播法）
      list.push(`file://media/${path.substring(mediaPrefix.length)}`);
      // 再给媒体沙箱路径本身的 file:// 形式
      list.push(`file://${path}`);
      // 文档 URI 兜底
      list.push(MediaHelper.toDocumentUri(path));
      // r632：最后回退到收敛时的隐藏播放兜底副本（沙箱真实文件，Video 组件稳定可播）
      const name: string = path.substring(path.lastIndexOf('/') + 1);
      try {
        const backup: string = MediaHelper.playbackBackupPath(
          getContext(this) as common.Context, name);
        list.push(`file://${backup}`);
      } catch (e) {
        // 拿不到 context 就跳过兜底候选
      }
    } else {
      list.push(MediaHelper.toDocumentUri(path));
      list.push(path);
    }
    return list;
  }

  /** 源加载失败：逐个候选源重试，全部失败后落系统打开（只走一次） */
  private async handleError(): Promise<void> {
    if (this.srcCandidateIndex + 1 < this.srcCandidates.length) {
      this.srcCandidateIndex++;
      this.src = this.srcCandidates[this.srcCandidateIndex];
      return;
    }
    if (this.fellBack) {
      return;
    }
    this.fellBack = true;
    const ctx = getContext(this) as common.UIAbilityContext;
    // r632：媒体库正本不能系统打开，改把隐藏兜底副本导出到公共目录再打开
    let openPath: string = this.filePath;
    if (this.filePath.startsWith('/data/storage/el2/media/')) {
      try {
        openPath = MediaHelper.playbackBackupPath(ctx as common.Context, this.fileName);
      } catch (e) {
        openPath = this.filePath;
      }
    }
    const ok: boolean = await MediaHelper.openPublicFile(ctx, openPath, this.fileName);
    if (!ok) {
      promptAction.showToast({ message: '打不开这个文件（没有能打开它的应用）' });
    }
    NavStore.pop();
  }

  // ---------------- 长按快进 / 快退 ----------------

  private startFastForward(): void {
    if (this.ffActive) {
      return;
    }
    this.ffActive = true;
    this.applyRate();
    this.indicator = '2x 快进中';
  }

  private stopFastForward(): void {
    if (!this.ffActive) {
      return;
    }
    this.ffActive = false;
    this.applyRate();
    if (!this.rwActive) {
      this.indicator = '';
    }
  }

  private seekBackOnce(): void {
    this.seekTo(this.currentTime - 5);
  }

  private startRewind(): void {
    if (this.rwActive) {
      return;
    }
    this.rwActive = true;
    this.indicator = '快退中';
    this.seekBackOnce();
    this.rwTimer = setInterval(() => {
      this.seekBackOnce();
    }, 300);
  }

  private stopRewind(): void {
    if (this.rwTimer >= 0) {
      clearInterval(this.rwTimer);
      this.rwTimer = -1;
    }
    if (!this.rwActive) {
      return;
    }
    this.rwActive = false;
    if (!this.ffActive) {
      this.indicator = '';
    }
    this.saveProgress(true);
  }

  /** 时间显示：不足 1 小时 m:ss，满 1 小时 h:mm:ss */
  private fmt(sec: number): string {
    const s: number = Math.max(0, Math.floor(sec));
    const h: number = Math.floor(s / 3600);
    const m: number = Math.floor((s % 3600) / 60);
    const r: number = s % 60;
    const rr: string = r < 10 ? `0${r}` : `${r}`;
    if (this.duration >= 3600 || h > 0) {
      const mm: string = m < 10 ? `0${m}` : `${m}`;
      return `${h}:${mm}:${rr}`;
    }
    return `${m}:${rr}`;
  }

  // ---------------- 视图 ----------------

  /** r296 顶栏：左 ✕ 关闭 + 文件名真居中（全宽居中文本垫底、不可点，✕ 在其上层）；右侧留空 */
  @Builder
  private topBar() {
    Stack() {
      Text(this.fileName)
        .fontSize(16)
        .fontColor(Color.White)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .textAlign(TextAlign.Center)
        .width('100%')
        .padding({ left: 52, right: 52 })
        .hitTestBehavior(HitTestMode.None)

      Row() {
        Button() {
          // r299：关闭字形换官方填充版（鸿蒙符号库 xmark_circle_fill，用户指定）
          // r300：按用户要求稍放大——钮 46×46、字形 28
          SymbolGlyph($r('sys.symbol.xmark_circle_fill'))
            .fontSize(28)
            .fontColor([Color.White])
        }
        .type(ButtonType.Circle)
        .width(46)
        .height(46)
        .backgroundColor(Color.Transparent)
        .onClick(() => {
          this.closePlayer();
        })
        Blank()
      }
      .width('100%')
    }
    .width('100%')
    .padding({
      left: 10,
      right: 10,
      top: this.isFullscreen ? 10 : Math.max(this.topInsetVp, 24) + 6,
      bottom: 8
    })
    // r300：按用户指令去掉栏背景——顶栏全透明，控件直接浮在视频上（r299 的材质三件套已撤）。
  }

  /** r296 底栏：进度行（时间 + 进度条 + 时间） + 控制行（倍速 / 中间簇 / 全屏） */
  @Builder
  private bottomBar() {
    Column() {
      // 进度行：两端时间标签
      Row({ space: 10 }) {
        Text(this.fmt(this.currentTime))
          .fontSize(13)
          .fontColor(Color.White)

        Slider({
          value: this.currentTime,
          min: 0,
          max: Math.max(this.duration, 1),
          step: 1
        })
          .layoutWeight(1)
          .trackColor('rgba(255, 255, 255, 0.3)')
          .selectedColor('#007AFF')
          .blockColor(Color.White)
          .onChange((value: number, mode: SliderChangeMode) => {
            if (mode === SliderChangeMode.Begin) {
              this.scrubbing = true;
            } else if (mode === SliderChangeMode.Moving) {
              this.currentTime = value;
            } else if (mode === SliderChangeMode.End || mode === SliderChangeMode.Click) {
              this.currentTime = value;
              this.controller.setCurrentTime(value, SeekMode.Accurate);
              this.scrubbing = false;
              this.saveProgress(true);
            }
            this.pokeControls();
          })

        Text(this.fmt(this.duration))
          .fontSize(13)
          .fontColor(Color.White)
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 8 })

      // 控制行：左倍速、中簇（真居中，叠在整行之上）、右全屏
      Stack() {
        Row() {
          Button() {
            Text(RATE_LABELS[this.rateIndex])
              .fontSize(14)
              .fontColor(Color.White)
          }
          .height(44)
          .padding({ left: 10, right: 10 })
          .backgroundColor(Color.Transparent)
          .onClick(() => {
            this.cycleRate();
          })

          Blank()

          Button() {
            SymbolGlyph(this.isFullscreen ? $r('sys.symbol.arrow_down_right_and_arrow_up_left') :
              $r('sys.symbol.arrow_up_left_and_arrow_down_right'))
              .fontSize(22)
              .fontColor([Color.White])
          }
          .type(ButtonType.Circle)
          .width(44)
          .height(44)
          .backgroundColor(Color.Transparent)
          .onClick(() => {
            this.toggleFullscreen();
          })
        }
        .width('100%')
        .padding({ left: 8, right: 8 })

        Row({ space: 4 }) {
          Button() {
            SymbolGlyph($r('sys.symbol.gobackward_15'))
              .fontSize(26)
              .fontColor([Color.White])
          }
          .type(ButtonType.Circle)
          .width(44)
          .height(44)
          .backgroundColor(Color.Transparent)
          .onClick(() => {
            this.seekBy(-15);
          })

          if (this.queue.length > 1) {
            Button() {
              SymbolGlyph($r('sys.symbol.backward_end_fill'))
                .fontSize(24)
                .fontColor([Color.White])
            }
            .type(ButtonType.Circle)
            .width(44)
            .height(44)
            .backgroundColor(Color.Transparent)
            .enabled(this.queueIndex > 0)
            .opacity(this.queueIndex > 0 ? 1 : 0.45)
            .onClick(() => {
              this.switchTo(this.queueIndex - 1);
            })
          }

          Button() {
            SymbolGlyph(this.playing ? $r('sys.symbol.pause_fill') : $r('sys.symbol.play_fill'))
              .fontSize(34)
              .fontColor([Color.White])
          }
          .type(ButtonType.Circle)
          .width(60)
          .height(60)
          .backgroundColor(Color.Transparent)
          .onClick(() => {
            this.togglePlay();
          })

          if (this.queue.length > 1) {
            Button() {
              SymbolGlyph($r('sys.symbol.forward_end_fill'))
                .fontSize(24)
                .fontColor([Color.White])
            }
            .type(ButtonType.Circle)
            .width(44)
            .height(44)
            .backgroundColor(Color.Transparent)
            .enabled(this.queueIndex < this.queue.length - 1)
            .opacity(this.queueIndex < this.queue.length - 1 ? 1 : 0.45)
            .onClick(() => {
              this.switchTo(this.queueIndex + 1);
            })
          }

          Button() {
            SymbolGlyph($r('sys.symbol.goforward_15'))
              .fontSize(26)
              .fontColor([Color.White])
          }
          .type(ButtonType.Circle)
          .width(44)
          .height(44)
          .backgroundColor(Color.Transparent)
          .onClick(() => {
            this.seekBy(15);
          })
        }
      }
      .width('100%')
      .padding({ top: 2, bottom: this.isFullscreen ? 10 : 26 })
    }
    .width('100%')
    // r300：同顶栏——底栏全透明（r299 的材质三件套已撤）。
  }

  /** r296 锁屏钮（左中）：未锁随控制层显隐；锁定后常驻半透明，只剩它能点 */
  @Builder
  private lockButton() {
    Button() {
      // r299：锁字形也换官方填充版（lock_fill / lock_open_fill，符号表锚定核实存在）
      SymbolGlyph(this.locked ? $r('sys.symbol.lock_fill') : $r('sys.symbol.lock_open_fill'))
        .fontSize(21)
        .fontColor([Color.White])
    }
    .type(ButtonType.Circle)
    .width(44)
    .height(44)
    // r301：必须显式给透明底——r300 撤掉深色圆盘底时连 backgroundColor 一起撤了，Button 无显式底色时
    // 会露出系统默认强调蓝填充（用户真机截图：锁钮变实心蓝盘）。透明底保留，字形直接浮在视频上。
    .backgroundColor(Color.Transparent)
    .opacity(this.locked ? 0.5 : 1)
    // r301：左距 12→36——横屏时锁钮正落在前摄挖孔上，用户要求往中间移一点点（竖屏只是略内移，无碍）。
    .margin({ left: 36 })
    .onClick(() => {
      this.toggleLock();
    })
  }

  build() {
    Stack() {
      if (this.src.length > 0) {
        Video({
          src: this.src,
          currentProgressRate: this.rate,
          controller: this.controller
        })
          .width('100%')
          .height('100%')
          .objectFit(ImageFit.Contain)
          .autoPlay(true)
          .controls(false)
          .loop(false)
          .onPrepared((event: PreparedInfo) => {
            this.duration = event.duration;
            this.maybeRestore();
          })
          .onUpdate((event: PlaybackInfo) => {
            if (!this.scrubbing) {
              this.currentTime = event.time;
            }
            if (this.playing && !this.scrubbing) {
              this.saveProgress(false);
            }
          })
          .onStart(() => {
            this.playing = true;
            this.armHideTimer();
          })
          .onPause(() => {
            this.saveProgress(true);
            this.playing = false;
            this.controlsVisible = true;
            this.clearHideTimer();
          })
          .onFinish(() => {
            PlaybackProgressStore.getInstance().clear(this.filePath);
            this.playing = false;
            this.controlsVisible = true;
            this.clearHideTimer();
          })
          .onError(() => {
            this.handleError();
          })
      }

      // 手势层：只盖视频中央带，顶/底栏是同 Stack 的上层兄弟，不会被挡。
      // 每半边 Exclusive 手势组：单击（切控制层）与长按（快进/快退）竞争，长按胜出后单击不触发。
      // r296：锁定后手势全部失效（在回调里按 locked 拦截）。
      Row() {
        Column()
          .layoutWeight(1)
          .height('100%')
          .gesture(
            GestureGroup(GestureMode.Exclusive,
              TapGesture({ count: 1 })
                .onAction(() => {
                  this.toggleControls();
                }),
              LongPressGesture({ repeat: false, duration: 500 })
                .onAction(() => {
                  if (!this.locked) {
                    this.startRewind();
                  }
                })
                .onActionEnd(() => {
                  this.stopRewind();
                })
                .onActionCancel(() => {
                  this.stopRewind();
                })
            )
          )
        Column()
          .layoutWeight(1)
          .height('100%')
          .gesture(
            GestureGroup(GestureMode.Exclusive,
              TapGesture({ count: 1 })
                .onAction(() => {
                  this.toggleControls();
                }),
              LongPressGesture({ repeat: false, duration: 500 })
                .onAction(() => {
                  if (!this.locked) {
                    this.startFastForward();
                  }
                })
                .onActionEnd(() => {
                  this.stopFastForward();
                })
                .onActionCancel(() => {
                  this.stopFastForward();
                })
            )
          )
      }
      .width('100%')
      .height('58%')

      // 长按中的中央提示
      if (this.indicator.length > 0) {
        Text(this.indicator)
          .fontSize(15)
          .fontColor(Color.White)
          .padding({ left: 14, right: 14, top: 8, bottom: 8 })
          // r299：沉浸光感三件套（材质 + 深色玻璃底 + 磨砂兜底）；r300 顶/底栏已全透明，本片不是栏、保留
          .backgroundColor('rgba(0, 0, 0, 0.55)')
          .systemMaterial(Theme.material())
          .backgroundBlurStyle(BlurStyle.Thin)
          .borderRadius(8)
      }

      // r297：覆盖层——一条全屏 Column 定位顶/底栏（SpaceBetween 钉在顶底），不再靠 .align()。
      // 整体 HitTestMode.Transparent：栏的空白处的触摸穿透到下面的手势层，
      // 按钮/进度条作为子节点照常响应。控制层隐藏时 Column 为空，全透明不挡触摸，
      // 点画面经手势层切回显示。
      Column() {
        if (this.controlsVisible && !this.locked) {
          this.topBar()
        }

        if (this.controlsVisible && !this.locked) {
          this.bottomBar()
        }
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.SpaceBetween)
      .hitTestBehavior(HitTestMode.Transparent)

      // r302：锁钮独立成层（不再放覆盖 Column 的中段行）——原先锁定时顶/底栏消失、
      // 中段行涨到全高，锁钮被重新居中，用户录屏证实点击锁定会上下跳动。
      // 现在锁钮在一条全屏 Row 里垂直居中，位置只由屏幕高度决定，与栏的显隐无关；
      // 排在覆盖 Column 之后（z 序同旧：锁钮在栏层之上），触摸穿透同旧。
      Row() {
        if (this.locked || this.controlsVisible) {
          this.lockButton()
        }
      }
      .width('100%')
      .height('100%')
      .alignItems(VerticalAlign.Center)
      .hitTestBehavior(HitTestMode.Transparent)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(Color.Black)
  }
}
