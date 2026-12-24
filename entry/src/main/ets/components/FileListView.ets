/**
 * 文件列表共享组件（r254 布局改版新增）。
 * 文件页与“详细信息”视图共用：搜索框、筛选芯片、文件卡片、多选模式、
 * 底部悬浮操作条（分享 / 另存为 / 删除）、文件详情弹窗、长按菜单、下载配置弹窗。
 * 只读下载目录、不改下载引擎；删除文件时若对应下载任务，一并删任务记录。
 */
import promptAction from '@ohos.promptAction';
import fs from '@ohos.file.fs';
import pasteboard from '@ohos.pasteboard';
import display from '@ohos.display';
import displaySync from '@ohos.graphics.displaySync';
import common from '@ohos.app.ability.common';
import { systemShare } from '@kit.ShareKit';
import { filePreview } from '@kit.PreviewKit';
import { fileManagerService } from '@kit.FileManagerServiceKit';
import { SegmentButton, SegmentButtonOptions, uiMaterial, ComponentContent } from '@kit.ArkUI';
import { BusinessError } from '@kit.BasicServicesKit';
import { NavStore } from '../services/NavStore';
import { buildMsBarContent, MsBarParams, MultiSelectBarHost, MS_BAR_SWAP_DELAY_MS } from '../components/MultiSelectBarDialog';
import { PlayerQueue, PlayerQueueItem } from '../services/PlayerQueue';
import { ImageQueue, ImageQueueItem } from '../services/ImageQueue';
import uniformTypeDescriptor from '@ohos.data.uniformTypeDescriptor';
import { Theme } from '../services/Theme';
import { TabScrollers, TabBarScrollHideTracker } from '../services/TabScrollers';
import { GlassDialog } from '../components/GlassDialog';
import { FileLister, ListedFile, FileKind, FileKindCounts } from '../utils/FileLister';
import { DownloadEngine } from '../services/DownloadEngine';
import { MediaHelper, SavePickerItem } from '../services/MediaHelper';
import { SettingsStore } from '../services/SettingsStore';
import { formatSize, maskUrlPassword } from '../utils/UrlUtils';
import { logInfo, logWarn } from '../utils/Logger';
import { UiActivity } from '../utils/UiActivity';
import { calcMenuWidth } from '../utils/MenuWidth';
import { FileThumbnail } from './FileThumbnail';
import { ThumbKind } from '../services/ThumbnailService';

/** r282：文件名 → UTD（ShareKit 分享记录与系统文件图标都用它）；按扩展名查，认不出时用通用文件类型 */
function utdOfFileName(fileName: string): string {
  const dot: number = fileName.lastIndexOf('.');
  const ext: string = dot >= 0 ? fileName.substring(dot + 1).toLowerCase() : '';
  if (ext.length > 0) {
    try {
      return uniformTypeDescriptor.getUniformDataTypeByFilenameExtension(ext);
    } catch (e) {
      // 落到通用文件类型
    }
  }
  return uniformTypeDescriptor.UniformDataType.FILE;
}

/** r751：多选操作条动作信号的实例隔离 id（文件页签与详细信息页各有一份
 * FileListView，动作信号走全局 AppStorage，必须认领 owner 才消费） */
let fileListInstanceSeq: number = 0;
function nextFileListInstanceId(): string {
  fileListInstanceSeq++;
  return `files-${fileListInstanceSeq}`;
}

/** r270：卡片在屏幕上的位置（长按菜单定位用） */
interface ItemArea {
  x: number;
  y: number;
  w: number;
  h: number;
}

/** r270：菜单弹出偏移（相对屏幕左上角，单位 vp） */
interface MenuOffset {
  dx: number;
  dy: number;
}

@Component
export struct FileListView {
  /** r751：待删快照（单文件删除独立一份，不覆盖进行中的多选集；
   * pendingDeleteBatch 区分多选批量删与单文件删，确认弹窗关闭即清） */
  private pendingDeletePaths: string[] = [];
  private pendingDeleteBatch: boolean = false;
  private pendingDeleteGen: number = 0; // r894 确认窗代次，旧窗 onDismiss 不清新窗待删集
  private deleteInFlight: boolean = false; // r894 删除防重入
  /** r406：多选态变化驱动操作条弹窗开/关（见 onMsMultiSelectChanged） */
  @Watch('onMsMultiSelectChanged') @Link multiSelect: boolean;
  @Link selectedPaths: string[];
  /** r832：滑动多选会话态（与 HomeTab 同构，系统文件管理同款）——
   * 只有右侧勾选列条带（右缘 64vp）负责刷选，列表主体上下滑永远是
   * 原生滚动。select：方向由起手行定（未选→整段选、已选→整段
   * 取消）；startPath/anchorIdx：起手行即锚点；base：拖前选中集
   * 快照，应用时以 base 为底只改锚点到当前手指行的范围，往回滑
   * 退出范围的行自动恢复拖前状态 */
  private dragSelActive: boolean = false;
  // r858 多选卡顿：可见列表与选中集缓存，避免刷选每行全量过滤/线性查找
  private visibleCache: ListedFile[] = [];
  private visibleCacheFiles: ListedFile[] = [];
  private visibleCacheFilter: string = '';
  private visibleCacheKeyword: string = '';
  private selectedCacheRef: string[] = [];
  private selectedCache: Set<string> = new Set<string>();
  private dragSelSelect: boolean = true;
  private dragSelStartPath: string = '';
  private dragSelAnchorIdx: number = -1;
  private dragSelBase: string[] = [];
  // r859 刷选增量：base 集 + 上次已应用范围，跨行只改差集
  private dragSelBaseSet: Set<string> = new Set<string>();
  private dragSelLastLo: number = -1;
  private dragSelLastHi: number = -1;
  private dragSelLastAnchor: number = -1;
  /** r447：滑动多选收尾的起手行 click 守卫（与 HomeTab 同款）——防
   * 手势收尾后派来的 click 把起手行刚应用的方向翻回去；下一次 List
   * 触摸 Down 无条件清除，不误伤后续真实点按 */
  private dragSelClickGuard: string = '';
  /** r448：滑动多选边缘自动滚动会话态（与 HomeTab 同构）——fingerY：
   * 最近一次手势事件的手指全局 Y；listTop / listBottom：List 本体
   * 全局纵区段（List.onAreaChange 实测，0 = 未知、自动滚动不启用）；
   * autoTimer：边缘滚动定时器 id（-1 = 未跑）；autoPrevOffset /
   * autoStuckArm：到头检测（上一拍滚动前偏移 + 已发过滚动的武装位） */
  private dragSelFingerY: number = 0;
  private dragSelTouchDownY: number = -1; // r894 落指 Y（刷选锚点）
  private dragSelListTop: number = 0;
  private dragSelListBottom: number = 0;
  private dragSelAutoDs: displaySync.DisplaySync | null = null; // r859 按帧驱动
  private dragSelAutoLastTs: number = 0;
  private dragSelAutoStuckSince: number = 0;
  private dragSelAutoPrevOffset: number = 0;
  private dragSelAutoStuckArm: boolean = false;
  /** r831：到头判定连续不变拍数（照首页 r807，文件页此前漏同步——
   * 单拍偏移未变即停表，手指停在尾部边缘区时滚动一拍就死） */
  private dragSelAutoStuckCount: number = 0;
  /** r254：父页面（文件页/详细信息页）发来的全选信号：selectAllSignal 自增触发 */
  @Prop @Watch('onSelectAllSignal') selectAllSignal: number = 0;
  /** r254：父页面发来的删除信号：自增触发删除确认弹窗 */
  @Prop @Watch('onDeleteSignal') deleteSignal: number = 0;
  /** r254：当前可见列表是否已全选（回写给父页面，顶部“全选 / 取消全选”按钮用） */
  @Link allSelected: boolean;
  @State files: ListedFile[] = [];
  /** r751：refresh 代次守卫（旧请求晚回来不覆盖新结果）与最近刷新时刻 */
  private refreshGeneration: number = 0;
  private lastRefreshAt: number = 0;
  /** r304：筛选芯片计数不再存 @State 快照（r264 的快照在真机上仍会停在 0 与列表脱节），
   * 改为 build() 内由 this.files 现算（FileLister.countByKind），与列表单一数据源、同帧一致 */
  @State filter: string = 'all';
  /** r406：筛选改 SegmentButton capsule（代自绘 chip）：计数文案原地改字
   * （syncFilterSegmentTexts，与 MainTabs 计数改字同法）；材质传首页分段
   * 同令牌 ULTRA_THIN（内容区渲染属真机待验，不预断）；选中配色按用户
   * 定版黑底白字（#000000 / #FFFFFF），未选保持组件默认 */
  @State filterSegmentOptions: SegmentButtonOptions = SegmentButtonOptions.capsule({
    buttons: [{ text: '全部(0)' }, { text: '视频(0)' }, { text: '照片(0)' }, { text: '音频(0)' }, { text: '其他(0)' }],
    fontSize: 14,
    selectedFontSize: 14,
    selectedBackgroundColor: '#000000', // r826 恢复纯黑选中块（用户定）
    selectedFontColor: '#FFFFFF',
    buttonPadding: { top: 8, bottom: 8, left: 8, right: 8 },
    backgroundColor: Color.Transparent // r825 轨道透明，材质由 Toggle 宿主 barMaterial 承担
  });
  @State filterSegmentIndexes: number[] = [0];
  @State filterSegmentToggleOn: boolean = false; // r825 Toggle 真材质宿主
  @State searchToggleOn: boolean = false;
  @State searchClearToggleOn: boolean = false;
  /** r406：多选操作条弹窗（驱动与桥见 onMsMultiSelectChanged 一带） */
  private msBarContent: ComponentContent<MsBarParams> | null = null;
  private msBarShown: boolean = false;
  /** r446：页内操作条宿主的挂载闸门（与 multiSelect 本体分开，与
   * HomeTab 同构）——仅页签形态（barTopInset > 0）有页签栏可换：进
   * 多选先等页签栏隐藏动画走完（MS_BAR_SWAP_DELAY_MS）再置 true 挂
   * 载，退多选即刻置 false 撤挂；详细信息页形态无页签栏，即刻置
   * true（与旧行为一致）。驱动见 onMsMultiSelectChanged */
  @State msHostShown: boolean = false;
  private msHostTimer: number = -1;
  /** r451：底部页签栏滚动隐藏跟踪器（与 HomeTab 同构，判定与阈值见
   * TabScrollers 的 TabBarScrollHideTracker 注）——仅页签形态
   * （barTopInset > 0）喂入：文件 List 的 onDidScroll 喂当前 offset，
   * 多选期间 suppressed 让位多选规则；详细信息页形态无页签栏、不喂
   * 不复位。结果经 'tabBarScrollHidden' 桥由 MainTabs 消费 */
  private barScrollHide: TabBarScrollHideTracker = new TabBarScrollHideTracker();
  /** r751：详细信息页形态的独立滚动容器（页签形态用 TabScrollers.files，
   * 两形态共用同一 Scroller 会串滚动位置，见 currentScroller） */
  private localScroller: Scroller = new Scroller();
  /** r406：弹窗三钮的动作信号（内容组件先写 'filesMsBarActionName' 再自增本键） */
  @StorageProp('filesMsBarActionSignal') @Watch('onFilesMsBarActionSignal') filesMsBarActionSignal: number = 0;
  private lastMsBarActionSignal: number = 0;
  /** r751：本实例的操作条 owner id（进多选/开弹窗时写 AppStorage
   * 'filesMsBarActionOwner' 认领，信号消费时核对，防两实例串动作） */
  private msInstanceId: string = nextFileListInstanceId();
  @State keyword: string = '';
  /** r417：搜索框「点按激活」制——进页时恒为 false（树里只有不可聚焦的
   * 占位行），用户点占位行才置 true 挂真 TextInput 并显式 requestFocus。
   * 沿革：r410 的 List defaultFocus 没拦住；r416 的 120ms 定时门也没拦
   * 住（用户确切路径：从首页点进文件页就弹——焦点是在真框挂载之后才被
   * 系统派发的，定时躲不过），故改确定性方案：不点不挂、离页即撤防
   * （aboutToDisappear 置 false），进页时树里永远先是占位。 */
  @State searchReady: boolean = false;
  @State loading: boolean = true;
  /** r277：长按菜单位置补偿用（Immersive 写进 AppStorage 的顶部安全区高度，与 HomeTab/Settings 同款读法） */
  @StorageProp('topInsetVp') topInsetVp: number = 48;
  bottomOffset: number = 100;
  tapMode: string = 'detailsPage';
  /** r422：宿主标题栏总高占位（vp）——仅文件页签传（Home 目标页标题栏关
   * 组件安全区后内容从 y=0 铺起，见 MainTabs r422 注）：>0 时把搜索行顶
   * 到栏下；详细信息页（自有标题栏 + 组件安全区如旧）不传、恒 0、布局
   * 不变。r424：页签形态的占位改在 List 首部（见 build 内 r424 注，
   * r422 的根列占位形态实测无滚动模糊、已废）。r425：两行再移出 List、
   * 改钉顶玻璃头部区（filesGlassHeader）。r427：玻璃带整带删除——搜索
   * 行 + 筛选分段行搬进宿主标题栏 bottomBuilder（MainTabs 的
   * filesBarBottom，与首页分段同托管同系统材质，用户定版要与首页
   * 一模一样的效果）；本字段回到「页签形态开关 + List 首占位高」两职，
   * 高度已含 bottomBuilder 的 FILES_BAR_BOTTOM_HEIGHT（FilesTab 传参） */
  barTopInset: number = 0;
  /** r427：标题栏两行的状态桥（仅页签形态消费，守卫见两 Watch 方法；
   * 状态本体仍归本组件的 keyword / filter，栏侧只写 AppStorage 本体、
   * 本组件落状态——与栏侧点按页内分段 / 页内搜索的原落点同一处）。
   * 'filesKeyword'：栏内搜索框 onChange 与 ✕ 清空写它；'filesFilterKind'：
   * 栏内分段点按写它。发布方向（计数 / 关键词 / 筛选键 / 激活标记的
   * 初始对齐）在 aboutToAppear 与 publishFilterCounts */
  @StorageProp('filesKeyword') @Watch('onBarKeywordChanged') barKeyword: string = '';
  @StorageProp('filesFilterKind') @Watch('onBarFilterKindChanged') barFilterKind: string = 'all';
  /** r254：初始筛选（详细信息页带入文件页当时的筛选，如 'video'） */
  @Prop initialFilter: string = 'all';
  private engine: DownloadEngine = DownloadEngine.getInstance();
  private menuController: CustomDialogController | null = null;
  private detailsController: CustomDialogController | null = null;
  private configController: CustomDialogController | null = null;
  private confirmController: CustomDialogController | null = null;
  /** r282：系统文件图标缓存（key = UTD，同类型共用一张）；取不到时卡片回退原类型字形 */
  @State fileIcons: Record<string, string | Resource> = {};
  /** r282：图标已请求过的 UTD（含失败的），避免每次刷新重复请求 */
  private iconRequested: Set<string> = new Set<string>();
  @State menuFile: ListedFile | null = null;
  @State detailsFile: ListedFile | null = null;
  @State configFile: ListedFile | null = null;
  @State configFileName: string = '';
  @State configUrl: string = '';
  /** r751：下拉刷新态（Refresh 组件绑定，刷新落定后复位） */
  @State pulling: boolean = false;
  /** r823 单列表（照首页 r808）：原 Swiper 5 档全挂载、每档一份完整
   * List+ForEach，文件页滑动要合成 5 份列表（已完成页单列表故顺滑，
   * 缩略图相同不是图的问题）。改只挂当前档一页，Scroller 仍按档保留
   * （切档滚动位置不丢）；内容本就不左右滑切页（r801 定版）。 */
  private segScrollers: Scroller[] = [new Scroller(), new Scroller(), new Scroller(),
    new Scroller(), new Scroller()];

  aboutToAppear(): void {
    // r825 分段材质在 Toggle 宿主随 build 取 barMaterial，选项不再钉实例
    this.filter = this.initialFilter;
    // r406：分段选中下标与初始筛选对齐（点按时 $$ 绑定先行本地对齐、
    // onFilterSegmentClicked 再落 filter，两向不打架、无反馈环）
    this.filterSegmentIndexes = [FileListView.filterIndexOf(this.initialFilter)];
    // r417：每次到访恒撤防——树里先只有占位行，真框靠点按激活（见
    // searchReady 字段注）；r416 的 120ms 定时置 true 已删（没拦住）
    this.searchReady = false;
    // r427：页签形态把标题栏两行的桥初始对齐到本组件状态（状态本体在
    // 本组件、栏侧只读渲染）：筛选键与关键词按本次到访的初值发布、
    // 激活标记恒撤防（与 searchReady 同规则——进页时栏里先是占位行，
    // 真框靠点按激活）。计数在 refresh() 里随文件集发布。详细信息页
    // 形态（barTopInset=0）不碰这套桥（其两行是页内本地状态）
    if (this.barTopInset > 0) {
      AppStorage.setOrCreate<string>('filesFilterKind', this.filter);
      AppStorage.setOrCreate<string>('filesKeyword', this.keyword);
      AppStorage.setOrCreate<boolean>('filesSearchArmed', false);
      // r451：进页时页签栏滚动隐藏复位为显示
      this.barScrollHide.reset();
    }
    // r751：先显缓存快照（FileLister.peekCached，脏标记未变才命中），
    // 再 refresh 拉最新——进页不再先闪「加载中」
    try {
      const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
      const cached: ListedFile[] | null = FileLister.peekCached(ctx);
      if (cached !== null && cached.length > 0) {
        this.files = cached;
        this.loading = false;
        this.loadFileIcons(cached);
        this.syncFilterSegmentTexts();
        this.publishMsBarCounts();
        this.publishFilterCounts();
      }
    } catch (e) {
      // 拿不到 context / 缓存不可用：照常走 refresh
    }
    this.refresh();
  }

  aboutToDisappear(): void {
    // r417：离页即撤防——下次进页时树里永远先是占位行（见 searchReady 字段注）
    this.searchReady = false;
    // r427：栏内搜索框同规则离页撤防（仅页签形态，理由见 aboutToAppear）
    if (this.barTopInset > 0) {
      AppStorage.setOrCreate<boolean>('filesSearchArmed', false);
    }
    // r751：离页作废操作条宿主延时挂载、清卡片区段表（防旧坐标串到下次到访）
    if (this.msHostTimer >= 0) {
      clearTimeout(this.msHostTimer);
      this.msHostTimer = -1;
    }
    this.fileItemAreas.clear();
    // r448：离页停边缘自动滚动定时器（防会话外残留滚动）
    this.dragSelAutoStop();
    // r406：弹窗是窗口级浮层，本组件销毁（如详细信息页退栈）时必须收掉，
    // 否则会悬在下层页面上方
    this.closeMsBarDialog();
  }

  /** r406：筛选键 ↔ 分段下标 */
  private static filterIndexOf(key: string): number {
    if (key === 'video') {
      return 1;
    }
    if (key === 'photo') {
      return 2;
    }
    if (key === 'audio') {
      return 3;
    }
    if (key === 'other') {
      return 4;
    }
    return 0;
  }

  private static filterKeyAt(index: number): string {
    if (index === 1) {
      return 'video';
    }
    if (index === 2) {
      return 'photo';
    }
    if (index === 3) {
      return 'audio';
    }
    if (index === 4) {
      return 'other';
    }
    return 'all';
  }

  /** r406：分段计数文案原地改字（SegmentButtonOptions 为 @Observed，
   * 与 MainTabs onHomeBarCountsChanged 同法；文案未变不写） */
  private syncFilterSegmentTexts(): void {
    const counts: FileKindCounts = this.kindCounts();
    const texts: string[] = [`全部(${counts.all})`, `视频(${counts.video})`, `照片(${counts.photo})`, `音频(${counts.audio})`, `其他(${counts.other})`];
    for (let i = 0; i < texts.length && i < this.filterSegmentOptions.buttons.length; i++) {
      if (this.filterSegmentOptions.buttons[i].text !== texts[i]) {
        this.filterSegmentOptions.buttons[i].text = texts[i];
      }
    }
  }

  /** r406：点按分段 → 落 filter（筛选行为与原 chip 逐字一致：只改 this.filter；
   * 可见集变化后把弹窗计数桥的总量刷新一遍） */
  private onFilterSegmentClicked(index: number): void {
    this.applyFilterIndex(index); // r823 单列表直接落档，不再经 Swiper changeIndex
  }


  private applyFilterIndex(index: number): void {
    this.filter = FileListView.filterKeyAt(index);
    this.filterSegmentIndexes = [index];
    this.onVisibleSetChanged();
    if (this.barTopInset > 0) {
      AppStorage.setOrCreate<string>('filesFilterKind', this.filter);
    }
  }

  /** r751：可见集变化（筛选/搜索）后收尾——选中集裁剪到可见集（被筛掉的
   * 不再算选中，防操作条计数与实际可见勾选脱节）、全选态重算、计数桥发布 */
  private onVisibleSetChanged(): void {
    const alive: Set<string> = new Set<string>();
    for (const f of this.visibleFiles()) {
      alive.add(f.path);
    }
    const kept: string[] = this.selectedPaths.filter((p: string) => alive.has(p));
    if (kept.length !== this.selectedPaths.length) {
      this.selectedPaths = kept;
    }
    this.allSelected = this.isAllSelected();
    this.publishMsBarCounts();
  }

  /** r406：弹窗计数桥（弹窗内容组件以 @StorageProp 读；值未变不写，
   * 与 HomeTab publishBarNumber 同款守卫） */
  private publishMsBarCounts(): void {
    const sel: number = this.selectedPaths.length;
    if (AppStorage.get<number>('filesBarSelectedCount') !== sel) {
      AppStorage.setOrCreate<number>('filesBarSelectedCount', sel);
    }
    const vis: number = this.visibleFiles().length;
    if (AppStorage.get<number>('filesBarVisibleCount') !== vis) {
      AppStorage.setOrCreate<number>('filesBarVisibleCount', vis);
    }
  }

  /** r427：标题栏搜索框的关键词到达 → 落本组件 keyword（与页内搜索框
   * onChange 的落点、副作用逐项一致：落状态 + 弹窗计数桥刷新）。
   * 守卫：仅页签形态消费（详细信息页形态的两行是页内本地状态，不受
   * AppStorage 影响）；同值不落（本组件在 aboutToAppear 的发布会让
   * 镜像同值到达，无副作用） */
  private onBarKeywordChanged(): void {
    if (this.barTopInset <= 0) {
      return;
    }
    if (this.barKeyword !== this.keyword) {
      this.keyword = this.barKeyword;
      this.onVisibleSetChanged();
    }
  }

  /** r427：标题栏分段点按的筛选键到达 → 落本组件 filter（与页内分段
   * onFilterSegmentClicked 的落点、副作用逐项一致）。守卫同
   * onBarKeywordChanged */
  private onBarFilterKindChanged(): void {
    if (this.barTopInset <= 0) {
      return;
    }
    if (this.barFilterKind !== this.filter) {
      const idx: number = FileListView.filterIndexOf(this.barFilterKind);
      // r823 单列表：直接落 filter 即切页（原 Swiper changeIndex 已删）
      this.filter = this.barFilterKind;
      this.filterSegmentIndexes = [idx];
      this.onVisibleSetChanged();
    }
  }

  /** r427：筛选计数桥（标题栏文件分段的文案数据源，MainTabs 以
   * @StorageProp 镜像后原地改字）。计数口径与页内分段同源
   * （kindCounts() 现算 this.files 全集）；值未变不写，与
   * publishMsBarCounts 同款守卫；仅页签形态发布 */
  private publishFilterCounts(): void {
    if (this.barTopInset <= 0) {
      return;
    }
    const counts: FileKindCounts = this.kindCounts();
    if (AppStorage.get<number>('filesCountAll') !== counts.all) {
      AppStorage.setOrCreate<number>('filesCountAll', counts.all);
    }
    if (AppStorage.get<number>('filesCountVideo') !== counts.video) {
      AppStorage.setOrCreate<number>('filesCountVideo', counts.video);
    }
    if (AppStorage.get<number>('filesCountPhoto') !== counts.photo) {
      AppStorage.setOrCreate<number>('filesCountPhoto', counts.photo);
    }
    if (AppStorage.get<number>('filesCountAudio') !== counts.audio) {
      AppStorage.setOrCreate<number>('filesCountAudio', counts.audio);
    }
    if (AppStorage.get<number>('filesCountOther') !== counts.other) {
      AppStorage.setOrCreate<number>('filesCountOther', counts.other);
    }
  }

  /** r406：多选态变化 → 操作条弹窗开/关（进多选先刷新计数再开，
   * 保证弹窗首帧数字就是本实例的）
   * r410：计数桥照常发布（迷你栏内容读同一套键）；弹窗打开断开——操作条
   * 改住 HdsTabs 迷你栏（MainTabs 的 miniBar 驱动），openMsBarDialog 保留
   * 原样作回退，关闭调用保持（没开过时关也无害）
   * r417：操作条定版改页内直挂（build 根 Stack 底部），本方法只剩计数
   * 发布与休眠弹窗的关闭保持，打开仍断开 */
  /** r451：文件 List 滚动回调（List.onDidScroll）——把当前 offset 喂
   * 页签栏隐藏跟踪器（仅页签形态，见 barScrollHide 字段注）；offset
   * 直读 Scroller 本体（与拖选边缘自动滚动同一读法），多选态作
   * suppressed 传入 */
  private onBarScrollFeed(): void {
    if (this.barTopInset > 0) {
      // r823 喂当前档 Scroller（原恒读 TabScrollers.files，非全部档时读的是
      // 全部档的静止 offset，底栏隐藏判定失真）
      const sc: Scroller = this.paneScroller();
      this.barScrollHide.feed((sc.currentOffset()?.yOffset ?? 0), this.multiSelect, sc.isAtEnd());
    }
  }

  /** r823 当前档 Scroller：全部档走 currentScroller（页签 TabScrollers.files/
   * 详细信息 localScroller），其余档各用 segScrollers 保滚动位置 */
  private paneScroller(): Scroller {
    const idx: number = FileListView.filterIndexOf(this.filter);
    return idx === 0 ? this.currentScroller() : this.segScrollers[idx];
  }

  private onMsMultiSelectChanged(): void {
    // r446：宿主挂载时序（闸门见 msHostShown 字段注，与 HomeTab 同构）
    // ——每次状态变化先作废待发延时；页签形态进多选重新排队（回调内
    // 复查 multiSelect，期间已退出则不挂），详细信息页形态即刻挂载；
    // 退多选即刻撤挂（页签栏恢复动画在已空出的栏位里播）
    if (this.msHostTimer >= 0) {
      clearTimeout(this.msHostTimer);
      this.msHostTimer = -1;
    }
    if (this.multiSelect) {
      // r751：认领操作条动作信号 owner（两实例隔离，见 msInstanceId 注）
      AppStorage.setOrCreate<string>('filesMsBarActionOwner', this.msInstanceId);
      this.publishMsBarCounts();
      if (this.barTopInset > 0) {
        this.msHostTimer = setTimeout(() => {
          this.msHostTimer = -1;
          if (this.multiSelect) {
            this.msHostShown = true;
          }
        }, MS_BAR_SWAP_DELAY_MS);
      } else {
        this.msHostShown = true;
      }
      return;
    }
    this.msHostShown = false;
    // r447：退多选时作废可能残留的滑动多选会话（与 HomeTab 同款）
    this.dragSelActive = false;
    this.dragSelStartPath = '';
    this.dragSelAnchorIdx = -1;
    this.dragSelBase = [];
    // r448：退多选同时停边缘自动滚动
    this.dragSelAutoStop();
    this.closeMsBarDialog();
  }

  private openMsBarDialog(): void {
    if (this.msBarShown) {
      return;
    }
    // r751：开弹窗即认领动作信号 owner
    AppStorage.setOrCreate<string>('filesMsBarActionOwner', this.msInstanceId);
    if (this.msBarContent === null) {
      this.msBarContent = new ComponentContent<MsBarParams>(this.getUIContext(),
        wrapBuilder(buildMsBarContent), { page: 'files', instanceId: this.msInstanceId });
    }
    this.msBarShown = true;
    this.getUIContext().getPromptAction().openCustomDialog(this.msBarContent, {
      alignment: DialogAlignment.Bottom,
      // 弹窗位置固定：不随键盘起落避让位移（开始嗅探收键盘后不跳变）
      keyboardAvoidMode: KeyboardAvoidMode.NONE,
      offset: { dx: 0, dy: -this.bottomOffset },
      isModal: false,
      autoCancel: false,
      maskColor: Color.Transparent,
      // r409：材质回选项级，但用打开处现造的独立新实例（最小参数：不要
      // interactive / lightEffect / applyShadow，不走 Theme.immersive 缓存）
      // ——r406 用的 Theme.immersive(THIN) 是与标题栏按钮共用的缓存单例，
      // 疑已被别的表面占用而在弹窗上成空操作。内容本身透明带描边（见
      // MultiSelectBarDialog），盒面材质全靠这一项
      // r485：用户点名弹窗也要带滑动光效——「现造独立实例」不变（r409 的
      // 真修复点），仅补 interactive + lightEffect 主题分色（浅蓝深白，
      // Theme.lightEffectColor）；打开处现造，取色即打开时当前主题
      systemMaterial: Theme.barMaterial(), // r825 多选弹窗与底栏同一实例
      // 交互关闭请求一律转调本页既有退出语义（关多选 + 清选中集，与父页面
      // 退出信号的落点一致），由多选态 Watch 统一关弹窗，不让弹窗自己关掉
      // 造成脱节；已不在多选态时才放行弹窗自行关闭
      onWillDismiss: (action) => {
        if (this.multiSelect) {
          this.multiSelect = false;
          this.clearSelection();
        } else {
          action.dismiss();
        }
      }
    }).catch((e: BusinessError) => {
      this.msBarShown = false;
      logWarn(`文件多选操作条弹窗打开失败: ${JSON.stringify(e)}`);
    });
  }

  private closeMsBarDialog(): void {
    if (!this.msBarShown || this.msBarContent === null) {
      return;
    }
    this.msBarShown = false;
    this.getUIContext().getPromptAction().closeCustomDialog(this.msBarContent).catch((e: BusinessError) => {
      logWarn(`文件多选操作条弹窗关闭失败: ${JSON.stringify(e)}`);
    });
  }

  /** r406：弹窗三钮动作回执（动作体与原 HdsActionBar 三钮 onClick 逐字一致） */
  private onFilesMsBarActionSignal(): void {
    if (this.filesMsBarActionSignal === this.lastMsBarActionSignal) {
      return;
    }
    this.lastMsBarActionSignal = this.filesMsBarActionSignal;
    // r751：实例隔离——不在多选态、或 owner 不是本实例的信号不消费
    // （文件页签与详细信息页两份 FileListView 共用同一全局信号键）
    if (!this.multiSelect ||
      (AppStorage.get<string>('filesMsBarActionOwner') ?? '') !== this.msInstanceId) {
      return;
    }
    const action: string = AppStorage.get<string>('filesMsBarActionName') ?? '';
    if (action === 'share') {
      this.shareSelected();
    } else if (action === 'save') {
      this.saveAsSelected();
    } else if (action === 'delete') {
      this.openDeleteSelectedConfirm();
    }
  }

  /** r751：当前形态的滚动容器——页签形态（barTopInset>0）用全局
   * TabScrollers.files（标题栏联动/回顶靠它），详细信息页形态用本实例
   * 独立 Scroller，防两形态串滚动位置 */
  private currentScroller(): Scroller {
    return this.barTopInset > 0 ? TabScrollers.files : this.localScroller;
  }

  /** 列出文件（可见时刷新：切页签回来、从详细信息页返回都会重新列） */
  private onVisibleChange(visible: boolean): void {
    if (visible) {
      this.refresh();
    }
  }

  async refresh(force: boolean = false): Promise<void> {
    // r751：代次守卫——并发 refresh 只认最后一次的结果，旧请求晚回来
    // 不覆盖；失败提示且保留现有列表（不再静默停在旧数据无感知）
    const generation: number = ++this.refreshGeneration;
    this.lastRefreshAt = Date.now();
    // r261：把 context 传给 FileLister，让文件页同时列沙箱下载目录（下载默认落点）
    // 与公共下载目录（导出副本）；拿不到 context 时按原行为只列公共目录
    let ctx: common.UIAbilityContext | undefined = undefined;
    try {
      ctx = getContext(this) as common.UIAbilityContext;
    } catch (e) {
      // 拿不到 context 就只列公共目录
    }
    let list: ListedFile[];
    try {
      // r831：force 透传——删除后/下拉刷新必须真扫，不吃内存缓存
      list = await FileLister.listDownloadDir(ctx, force);
    } catch (e) {
      if (generation === this.refreshGeneration) {
        this.loading = false;
        promptAction.showToast({
          message: `文件列表刷新失败: ${(e as Error).message || ''}`
        });
      }
      return;
    }
    if (generation !== this.refreshGeneration) {
      return;
    }
    this.files = list;
    this.loading = false;
    this.loadFileIcons(list);
    // 删掉的文件不再选中
    const alive: Set<string> = new Set<string>();
    for (const f of list) {
      alive.add(f.path);
    }
    // r751：卡片区段表清掉已不存在的路径（防长按菜单/拖选命中幽灵行）
    for (const key of Array.from(this.fileItemAreas.keys())) {
      if (!alive.has(key)) {
        this.fileItemAreas.delete(key);
      }
    }
    this.selectedPaths = this.selectedPaths.filter((p: string) => alive.has(p));
    this.allSelected = this.isAllSelected();
    // r406：文件集变了 → 分段计数文案与弹窗计数桥同步刷新
    this.syncFilterSegmentTexts();
    this.publishMsBarCounts();
    // r427：标题栏分段的计数桥同帧发布（仅页签形态，方法内守卫）
    this.publishFilterCounts();
  }

  private visibleFiles(): ListedFile[] {
    if (this.visibleCacheFiles === this.files && this.visibleCacheFilter === this.filter
      && this.visibleCacheKeyword === this.keyword) {
      return this.visibleCache;
    }
    this.visibleCache = FileLister.filter(this.files, this.filter, this.keyword);
    this.visibleCacheFiles = this.files;
    this.visibleCacheFilter = this.filter;
    this.visibleCacheKeyword = this.keyword;
    return this.visibleCache;
  }

  private isSelected(path: string): boolean {
    if (this.selectedCacheRef !== this.selectedPaths) {
      this.selectedCacheRef = this.selectedPaths;
      this.selectedCache = new Set<string>(this.selectedPaths);
    }
    return this.selectedCache.has(path);
  }

  private toggleSelect(path: string): void {
    if (this.isSelected(path)) {
      this.selectedPaths = this.selectedPaths.filter((p: string) => p !== path);
    } else {
      this.selectedPaths = [...this.selectedPaths, path];
    }
    this.allSelected = this.isAllSelected();
    this.publishMsBarCounts();
  }

  /** r447：滑动多选——全局 Y 命中哪一行（fileItemAreas 是 r270 起
   * 卡片 Row.onAreaChange 实测的全局纵区段，与手势 fingerList 的
   * globalY 同为窗口坐标；按当前可见顺序查，行间 8vp 间隙不在表
   * 内、天然不命中） */
  private dragSelRowAt(globalY: number): string {
    const visible: ListedFile[] = this.visibleFiles();
    for (const f of visible) {
      const area: ItemArea | undefined = this.fileItemAreas.get(f.path);
      if (area !== undefined && area.h > 0 && globalY >= area.y && globalY < area.y + area.h) {
        return f.path;
      }
    }
    return '';
  }

  /** r448：滑动多选——全局 Y 命中行的可见序下标（dragSelRowAt 的
   * 下标版；自动滚动时内容在静止手指下移动，靠下标定位当前行） */
  private dragSelIndexAt(globalY: number): number {
    const visible: ListedFile[] = this.visibleFiles();
    for (let i = 0; i < visible.length; i++) {
      const area: ItemArea | undefined = this.fileItemAreas.get(visible[i].path);
      if (area !== undefined && area.h > 0 && globalY >= area.y && globalY < area.y + area.h) {
        return i;
      }
    }
    return -1;
  }

  /** r831：全局 Y 的最近行下标（钳制版 dragSelIndexAt）——手指落在
   * 尾部最后一行下方（行间隙/多选胶囊带）或顶缘占位区时精确命中
   * 为 -1，原 dragSelBegin 整段惰性、边缘自动滚动根本不启动，尾部
   * 下滑既不选也不滚（条带 priorityGesture 还吃掉原生滚动）。
   * 回退口径：取区段顶缘在手指上方（含）的最后一行；手指在首行
   * 上方则取首行。无任何行区段时回 -1 */
  private dragSelNearestIndexAt(globalY: number): number {
    const visible: ListedFile[] = this.visibleFiles();
    let best: number = -1;
    for (let i = 0; i < visible.length; i++) {
      const area: ItemArea | undefined = this.fileItemAreas.get(visible[i].path);
      if (area === undefined || area.h <= 0) {
        continue;
      }
      if (globalY >= area.y && globalY < area.y + area.h) {
        return i;
      }
      if (area.y <= globalY) {
        best = i;
      } else if (best < 0) {
        return i;
      }
    }
    return best;
  }

  /** r832：锚点范围应用（系统文件管理同款，与 HomeTab 同构）——以
   * 拖前快照 base 为底，只把锚点行到当前手指行之间的范围统一设为
   * 目标状态，整表一次赋值并同步 allSelected/计数桥。往回滑范围
   * 收缩，退出范围的行自动恢复 base 的拖前状态；快速拖动跨多行由
   * 范围整段覆盖，不跳行。base 中不在当前可见集的选中（其他分类/
   * 被搜索过滤）原样保留 */
  private dragSelApplyTo(curIdx: number): void {
    const visible: ListedFile[] = this.visibleFiles();
    if (curIdx < 0 || curIdx >= visible.length || visible.length === 0) {
      return;
    }
    let anchor: number = visible.findIndex((f: ListedFile) => f.path === this.dragSelStartPath);
    if (anchor < 0) {
      anchor = Math.min(Math.max(this.dragSelAnchorIdx, 0), visible.length - 1);
    }
    const lo: number = Math.min(anchor, curIdx);
    const hi: number = Math.max(anchor, curIdx);
    // r859 同范围不重算（手势事件频率远高于跨行频率）
    if (lo === this.dragSelLastLo && hi === this.dragSelLastHi && anchor === this.dragSelLastAnchor) {
      return;
    }
    const next: Set<string> = new Set<string>(this.selectedPaths);
    // 退出上次范围的行恢复拖前状态
    if (this.dragSelLastLo >= 0) {
      for (let i = this.dragSelLastLo; i <= this.dragSelLastHi && i < visible.length; i++) {
        if (i < lo || i > hi) {
          if (this.dragSelBaseSet.has(visible[i].path)) { next.add(visible[i].path); }
          else { next.delete(visible[i].path); }
        }
      }
    }
    for (let i = lo; i <= hi; i++) {
      if (this.dragSelSelect) { next.add(visible[i].path); } else { next.delete(visible[i].path); }
    }
    this.dragSelLastLo = lo; this.dragSelLastHi = hi; this.dragSelLastAnchor = anchor;
    // 顺序：base 原序在前、范围新增按可见序补尾（Set 判重，消 indexOf O(n²)）
    const out: string[] = [];
    const seen: Set<string> = new Set<string>();
    for (const path of this.dragSelBase) {
      if (next.has(path) && !seen.has(path)) { seen.add(path); out.push(path); }
    }
    for (let i = lo; i <= hi; i++) {
      if (next.has(visible[i].path) && !seen.has(visible[i].path)) { seen.add(visible[i].path); out.push(visible[i].path); }
    }
    // base 外的既有选中（其他分类/被过滤）保留
    for (const path of this.selectedPaths) {
      if (next.has(path) && !seen.has(path)) { seen.add(path); out.push(path); }
    }
    this.selectedPaths = out;
    this.allSelected = this.isAllSelected();
    this.publishMsBarCounts();
  }

  /** r448：多选操作条栏带高（胶囊 58 + 距底 bottomOffset，两形态
   * 通用）——列表底缘以下这段被胶囊盖住，自动滚动的底部边缘区以
   * 胶囊顶缘为有效底界 */
  private dragSelBandH(): number {
    return 58 + this.bottomOffset;
  }

  /** r448：手指 Y 的边缘区判定——回 [方向, 步长]：方向 −1 上滚 /
   * +1 下滚 / 0 不在区内；边缘区为列表顶缘内 64vp 与有效底界（胶囊
   * 顶缘）上 64vp；步长随侵入深度由 2vp 线性放大到 14vp */
  private dragSelEdge(y: number): number[] {
    if (this.dragSelListBottom <= this.dragSelListTop) {
      return [0, 0];
    }
    const topEnd: number = this.dragSelListTop + this.barTopInset + 64; // r894 顶部区从标题栏底缘算
    if (y < topEnd) {
      const depth: number = Math.min(64, Math.max(0, topEnd - y));
      return [-1, 2 + 12 * depth / 64];
    }
    const botStart: number = this.dragSelListBottom - this.dragSelBandH() - 64;
    if (y > botStart) {
      const depth: number = Math.min(64, Math.max(0, y - botStart));
      return [1, 2 + 12 * depth / 64];
    }
    return [0, 0];
  }

  /** r859：停边缘自动滚动（DisplaySync 按帧驱动，停即注销） */
  private dragSelAutoStop(): void {
    if (this.dragSelAutoDs !== null) {
      try { this.dragSelAutoDs.stop(); } catch (e) { }
      this.dragSelAutoDs = null;
    }
    this.dragSelAutoLastTs = 0;
    this.dragSelAutoStuckSince = 0;
    this.dragSelAutoPrevOffset = 0;
    this.dragSelAutoStuckArm = false;
    this.dragSelAutoStuckCount = 0;
  }

  private dragSelAutoUpdate(): void {
    if (!this.dragSelActive) {
      this.dragSelAutoStop();
      return;
    }
    if (this.dragSelEdge(this.dragSelFingerY)[0] !== 0) {
      if (this.dragSelAutoDs === null) {
        try {
          const ds: displaySync.DisplaySync = displaySync.create();
          ds.setExpectedFrameRateRange({ min: 0, max: 120, expected: 120 });
          ds.on('frame', (info: displaySync.IntervalInfo) => {
            const ts: number = info.timestamp / 1000000;
            const dt: number = this.dragSelAutoLastTs > 0 ? Math.min(50, ts - this.dragSelAutoLastTs) : 16;
            this.dragSelAutoLastTs = ts;
            this.dragSelAutoTick(dt);
          });
          this.dragSelAutoDs = ds;
          ds.start();
        } catch (e) {
          this.dragSelAutoDs = null;
        }
      }
    } else {
      this.dragSelAutoStop();
    }
  }

  /** r859：按帧匀速滚动——原 40ms 步长 edge[1] 换算为速度，dt 缩放；
   * 到头判定改时间窗（偏移 150ms 不变停），防按帧误停/停手后仍滚 */
  private dragSelAutoTick(dtMs: number): void {
    if (!this.dragSelActive || !this.multiSelect) {
      this.dragSelAutoStop();
      return;
    }
    const edge: number[] = this.dragSelEdge(this.dragSelFingerY);
    if (edge[0] === 0) {
      this.dragSelAutoStop();
      return;
    }
    const offset: number = (this.paneScroller().currentOffset()?.yOffset ?? 0);
    const now: number = Date.now();
    if (this.dragSelAutoStuckArm && offset === this.dragSelAutoPrevOffset) {
      if (this.dragSelAutoStuckSince === 0) { this.dragSelAutoStuckSince = now; }
      if (now - this.dragSelAutoStuckSince >= 150) {
        this.dragSelAutoStop();
        return;
      }
    } else {
      this.dragSelAutoStuckSince = 0;
    }
    this.dragSelApplyTo(this.dragSelNearestIndexAt(this.dragSelFingerY));
    this.paneScroller().scrollBy(0, edge[0] * edge[1] * dtMs / 40);
    this.dragSelAutoPrevOffset = offset;
    this.dragSelAutoStuckArm = true;
  }

  /** r448：右侧条带点按——切换点中行（与卡片点按多选分支同一路径
   * toggleSelect；条带已遮住选择圈列，卡片本体不会再收到这次点按，
   * 不会二次翻转） */
  private dragSelTapToggle(globalY: number): void {
    const path: string = this.dragSelRowAt(globalY);
    if (path.length === 0) {
      return;
    }
    // 新触摸先清拖选守卫（与 List 触摸 Down 清守卫同规则）
    this.dragSelClickGuard = '';
    this.toggleSelect(path);
  }

  /** r832：滑动多选起手（条带 PanGesture 识别时触发）——起手行
   * （间隙/尾部/顶缘回退最近行，r831 口径扩到条带内恒生效）为锚点
   * 并决定整段方向，拖前选中集存快照后立即应用单行范围 */
  private dragSelBegin(globalY: number): void {
    // r448：新拖动先清上一段拖选可能残留的 click 守卫（条带触摸不
    // 经 List，List 触摸 Down 的清守卫够不着它，见 dragSelTapToggle）
    this.dragSelClickGuard = '';
    this.dragSelFingerY = globalY;
    const anchorY: number = this.dragSelTouchDownY >= 0 ? this.dragSelTouchDownY : globalY;
    const idx: number = this.dragSelNearestIndexAt(anchorY);
    const visible: ListedFile[] = this.visibleFiles();
    const path: string = idx >= 0 && idx < visible.length ? visible[idx].path : '';
    if (path.length === 0) {
      this.dragSelActive = false;
      this.dragSelAnchorIdx = -1;
      this.dragSelAutoStop();
      return;
    }
    this.dragSelActive = true;
    this.dragSelStartPath = path;
    this.dragSelAnchorIdx = idx;
    this.dragSelSelect = !this.isSelected(path);
    this.dragSelBase = this.selectedPaths.slice();
    this.dragSelBaseSet = new Set<string>(this.dragSelBase);
    this.dragSelLastLo = -1; this.dragSelLastHi = -1; this.dragSelLastAnchor = -1;
    this.dragSelApplyTo(this.dragSelNearestIndexAt(globalY));
    this.dragSelAutoUpdate();
  }

  /** r832：滑动多选拖动中——当前手指行作范围端点重算（往回滑收缩、
   * 退出范围的行恢复拖前状态，见 dragSelApplyTo） */
  private dragSelMove(globalY: number): void {
    if (!this.dragSelActive) {
      return;
    }
    this.dragSelFingerY = globalY;
    this.dragSelApplyTo(this.dragSelNearestIndexAt(globalY));
    this.dragSelAutoUpdate();
  }

  /** r447：滑动多选收尾（抬手/手势取消）——置起手行 click 守卫并清
   * 会话态（守卫语义见 dragSelClickGuard 字段注） */
  private dragSelFinish(): void {
    // r448：收尾先停边缘自动滚动（抬手/取消/退多选都经此或 Watch）
    this.dragSelAutoStop();
    if (this.dragSelActive && this.dragSelStartPath.length > 0) {
      this.dragSelClickGuard = this.dragSelStartPath;
    }
    this.dragSelActive = false;
    this.dragSelStartPath = '';
    this.dragSelAnchorIdx = -1;
    this.dragSelBase = [];
    this.dragSelBaseSet = new Set<string>();
    this.dragSelLastLo = -1; this.dragSelLastHi = -1; this.dragSelLastAnchor = -1;
  }

  private selectAll(): void {
    this.selectedPaths = this.visibleFiles().map((f: ListedFile) => f.path);
    this.allSelected = this.isAllSelected();
    this.publishMsBarCounts();
  }

  private clearSelection(): void {
    this.selectedPaths = [];
    this.allSelected = false;
    this.publishMsBarCounts();
  }

  private isAllSelected(): boolean {
    const vis: ListedFile[] = this.visibleFiles();
    if (vis.length === 0 || this.selectedPaths.length < vis.length) {
      return false;
    }
    // r751：选中集先建 Set 再判（原 every+includes 是 O(n²)，大列表卡）
    const selected: Set<string> = new Set<string>(this.selectedPaths);
    return vis.every((f: ListedFile) => selected.has(f.path));
  }

  /**
   * 父页面全选信号到了：按当前是否已全选切换。
   * r264 根因：原来读父页面传来的 selectAllWant，但 selectAllSignal 与 selectAllWant 是两个 @Prop，
   * 父页面同帧改两个值时 @Watch 回调里读到的 selectAllWant 还是旧值——第一次点全选走到清空分支（什么都不做），
   * 第二次点时 selectAllWant 才追上新值，全选才生效，所以必须双击。现按子组件自己的 isAllSelected() 切换，
   * 单次点击即生效；selectAllWant 已删。
   */
  private onSelectAllSignal(): void {
    if (this.selectAllSignal <= 0) {
      return;
    }
    if (this.isAllSelected()) {
      this.clearSelection();
    } else {
      this.selectAll();
    }
  }

  /** 父页面删除信号到了：弹删除确认（选中的文件为空时不做事，父页面也会把按钮置灰） */
  private onDeleteSignal(): void {
    if (this.deleteSignal <= 0 || this.selectedPaths.length === 0) {
      return;
    }
    this.openDeleteSelectedConfirm();
  }

  /** 文件名是否命中当前搜索（命中时文件名显示蓝色） */
  private isMatched(file: ListedFile): boolean {
    const kw: string = this.keyword.trim().toLowerCase();
    return kw.length > 0 && file.name.toLowerCase().includes(kw);
  }

  /** 点卡片：多选模式下勾选；详情弹窗形态（FileDetails 页内嵌）开详情弹窗；
   * r302：文件页形态改为直接打开文件（与首页任务卡 r294 同规则——视频进内置播放器、
   * 其余走预览/系统打开），不再先进 FileDetails 页 */
  private onCardTap(file: ListedFile): void {
    if (this.multiSelect) {
      // r447：滑动多选收尾守卫——本次触摸若已走完一段拖选，起手行
      // 的点按跳过一次，防刚应用的方向被翻回（见 dragSelClickGuard）
      if (this.dragSelClickGuard === file.path) {
        this.dragSelClickGuard = '';
        return;
      }
      this.toggleSelect(file.path);
      return;
    }
    if (this.tapMode === 'dialog') {
      this.openDetailsDialog(file);
      return;
    }
    this.openFile(file);
  }

  /** 打开文件：r282 先试 PreviewKit 系统快速预览（可预览就在应用内打开），否则走原来的系统应用打开 */
  private async openFile(file: ListedFile): Promise<void> {
    // r295：视频改走内置播放器（长按快进/快退、横竖屏），其余文件保持原路
    if (MediaHelper.isVideoFile(file.name)) {
      // r296：给播放器写队列——当前显示（筛选后）列表里的视频文件，按显示顺序
      const queue: PlayerQueueItem[] = this.visibleFiles()
        .filter((f: ListedFile) => MediaHelper.isVideoFile(f.name))
        .map((f: ListedFile): PlayerQueueItem => {
          const item: PlayerQueueItem = { filePath: f.path, fileName: f.name };
          return item;
        });
      PlayerQueue.set(queue);
      NavStore.push('VideoPlayer', { filePath: file.path, fileName: file.name });
      return;
    }
    // r751：音频改走内置播放器（队列与视频同规矩——当前显示列表里的
    // 音频文件按显示顺序，可上下首）
    if (file.kind === FileKind.AUDIO) {
      const audioQueue: PlayerQueueItem[] = this.visibleFiles()
        .filter((f: ListedFile) => f.kind === FileKind.AUDIO)
        .map((f: ListedFile): PlayerQueueItem => {
          const item: PlayerQueueItem = { filePath: f.path, fileName: f.name };
          return item;
        });
      PlayerQueue.set(audioQueue);
      NavStore.push('AudioPlayer', { filePath: file.path, fileName: file.name });
      return;
    }
    // r344：图片改走内置查看器（系统 PreviewKit 对 JPG 只出通用文档页、看不到图）；
    // 队列与视频同规矩——当前显示（筛选后）列表里的图片文件，按显示顺序，可左右翻页
    if (MediaHelper.isImageFile(file.name)) {
      const imgQueue: ImageQueueItem[] = this.visibleFiles()
        .filter((f: ListedFile) => MediaHelper.isImageFile(f.name))
        .map((f: ListedFile): ImageQueueItem => {
          const item: ImageQueueItem = { filePath: f.path, fileName: f.name };
          return item;
        });
      ImageQueue.set(imgQueue);
      NavStore.push('ImageViewer', { filePath: file.path, fileName: file.name });
      return;
    }
    const ctx = getContext(this) as common.UIAbilityContext;
    const uri: string = MediaHelper.toDocumentUri(file.path);
    try {
      const can: boolean = await filePreview.canPreview(ctx, uri);
      if (can) {
        await filePreview.openPreview(ctx, { title: file.name, uri: uri, mimeType: MediaHelper.mimeOf(file.name) });
        return;
      }
    } catch (e) {
      // 预览不可用，落到原来的打开方式
    }
    const ok: boolean = await MediaHelper.openPublicFile(ctx, file.path, file.name);
    if (!ok) {
      promptAction.showToast({ message: '打不开这个文件（没有能打开它的应用）' });
    }
  }

  /**
   * 文件对应的原始下载链接。r751 匹配口径收紧：先按完整路径精确匹配
   * 任务，再按任务产物记录路径匹配（转码/提取的产物文件也能找回源
   * 链接），最后仅当同名任务唯一时才按文件名匹配——同名多任务不再
   * 随便认领第一条的链接。
   */
  private sourceUrlOf(file: ListedFile): string {
    const tasks = this.engine.getAllTasks();
    for (const t of tasks) {
      if (t.filePath.length > 0 && t.filePath === file.path) {
        return t.url;
      }
    }
    for (const t of tasks) {
      if (this.artifactPathsOf(t.artifactPathsJson).includes(file.path)) {
        return t.url;
      }
    }
    const sameName = tasks.filter((t) => t.fileName === file.name);
    return sameName.length === 1 ? sameName[0].url : '';
  }

  /** 解析任务产物记录的路径表（artifactPathsJson，脏数据按空表） */
  private artifactPathsOf(json: string): string[] {
    try {
      const parsed: Object = JSON.parse(json) as Object;
      if (!Array.isArray(parsed)) {
        return [];
      }
      const out: string[] = [];
      for (const item of parsed as Object[]) {
        const rec: Record<string, Object> = item as Record<string, Object>;
        if (typeof rec.path === 'string' && (rec.path as string).length > 0) {
          out.push(rec.path as string);
        }
      }
      return out;
    } catch (e) {
      return [];
    }
  }

  /** r946：文件页删除任务匹配与 sourceUrlOf 同口径（filePath 或产物记录），
   * 公共副本展示时也能命中沙箱正本任务，deleteTask 一并删两根 */
  private taskForDeletePath(path: string) {
    const tasks = this.engine.getAllTasks();
    for (const t of tasks) {
      if (t.filePath.length > 0 && t.filePath === path) {
        return t;
      }
    }
    for (const t of tasks) {
      if (this.artifactPathsOf(t.artifactPathsJson).includes(path)) {
        return t;
      }
    }
    return undefined;
  }

  /** r946：任务全部已知路径（展示路径+filePath+产物记录），相册映射任一键命中即删 */
  private knownPathsForDelete(path: string): string[] {
    const out: string[] = [path];
    const task = this.taskForDeletePath(path);
    if (task) {
      if (task.filePath.length > 0 && !out.includes(task.filePath)) {
        out.push(task.filePath);
      }
      for (const ap of this.artifactPathsOf(task.artifactPathsJson)) {
        if (!out.includes(ap)) {
          out.push(ap);
        }
      }
    }
    return out;
  }

  /** r751：复制原始下载链接（剪贴板写入成功才提示，失败报因） */
  private copyLink(file: ListedFile): void {
    const url: string = this.sourceUrlOf(file);
    if (url.length === 0) {
      return;
    }
    try {
      const pb = pasteboard.getSystemPasteboard();
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, url);
      pb.setData(data).then(() => {
        promptAction.showToast({ message: '链接已复制' });
      }).catch((e: Error) => {
        promptAction.showToast({ message: `复制失败: ${e.message || ''}` });
      });
    } catch (e) {
      promptAction.showToast({ message: `复制失败: ${(e as Error).message || ''}` });
    }
  }

  /** r751：详情弹窗「所在位置」文案——公共 Download/OneDM（含子文件夹
   * 标注）、系统 Download 其他位置、软件内目录待迁移，三分 */
  private locationLabelOf(file: ListedFile): string {
    if (file.path.includes('/Download/com.example.onedm.lite/')) {
      return file.folderLabel.length > 0 ? `Download/OneDM/${file.folderLabel}` : 'Download/OneDM';
    }
    if (file.path.startsWith('/storage/Users/currentUser/')) {
      return '系统 Download 目录';
    }
    return '软件内下载目录（待迁移到 Download/OneDM）';
  }

  /**
   * r751：定位文件所在文件夹（卡片右侧文件夹钮）——公共目录先试拉起
   * 系统文件管理器定位，失败回退 app 内目录页（FolderView）；软件内
   * 目录文件管理器够不着，直接走目录页。
   */
  private openFolderOf(file: ListedFile): void {
    const slash: number = file.path.lastIndexOf('/');
    const dirPath: string = slash > 0 ? file.path.substring(0, slash) : '';
    if (dirPath.length === 0) {
      promptAction.showToast({ message: '找不到这个文件所在目录' });
      return;
    }
    // r894：Download/OneDM（物理 Download/com.example.onedm.lite）也是
    // 公共目录，不再排除——此前排除它导致绝大多数文件只进 app 内目录页。
    // 华为官方拉起指定目录口径：startAbility 拉起
    // com.huawei.hmos.filemanager/MainAbility，parameters.fileUri 传
    // 文档 URI；传文件本身的 URI 让文件管理器定位到该文件所在目录
    // 并定位文件，拉起失败回退 app 内目录页（FolderView 高亮）。
    const isPublic: boolean = dirPath.startsWith('/storage/Users/currentUser/');
    const uri: string = MediaHelper.toDocumentUri(file.path);
    logInfo(`[r894] 文件夹定位系统文件管理器 dir=${dirPath} fileUri=${uri} public=${isPublic}`);
    if (!isPublic) {
      this.openFolderViewFallback(file, dirPath);
      return;
    }
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      ctx.startAbility({
        bundleName: 'com.huawei.hmos.filemanager',
        abilityName: 'MainAbility',
        parameters: { fileUri: uri }
      }).catch((e: Error) => {
        promptAction.showToast({
          message: `拉起系统文件管理器失败: ${e.message || ''}，回退 app 内目录页`
        });
        this.openFolderViewFallback(file, dirPath);
      });
    } catch (e) {
      promptAction.showToast({
        message: `拉起系统文件管理器失败: ${(e as Error).message || ''}，回退 app 内目录页`
      });
      this.openFolderViewFallback(file, dirPath);
    }
  }

  /** r751：app 内目录页回退（FolderView 高亮目标文件） */
  private openFolderViewFallback(file: ListedFile, dirPath: string): void {
    let dirLabel: string = file.folderLabel;
    if (dirLabel.length > 0) {
      const slash: number = dirLabel.lastIndexOf('/');
      if (slash >= 0) {
        dirLabel = dirLabel.substring(slash + 1);
      }
    }
    if (dirLabel.length === 0) {
      dirLabel = file.path.includes('/Download/com.example.onedm.lite/')
        ? '公共下载目录' : '软件内下载目录';
    }
    NavStore.push('FolderView', {
      dirPath: dirPath,
      targetPath: file.path,
      dirLabel: dirLabel
    });
  }

  // ---------------- 详情弹窗 ----------------

  private openDetailsDialog(file: ListedFile): void {
    this.detailsFile = file;
    this.detailsController?.close();
    this.detailsController = new CustomDialogController({
      builder: GlassDialog({
        showCancel: false, // r778：纯菜单/单选/信息窗无取消钮，点空白/返回/侧滑关闭
        contentBuilder: () => {
          this.detailsDialogContent();
        },
        onDismiss: () => {
          this.detailsFile = null;
        }
      }),
      alignment: DialogAlignment.Center,
      // 弹窗位置固定：不随键盘起落避让位移（开始嗅探收键盘后不跳变）
      keyboardAvoidMode: KeyboardAvoidMode.NONE,
      openAnimation: { duration: 0 },
      closeAnimation: { duration: 0 },
      autoCancel: true, // r778：点空白关闭
      customStyle: false,
      backgroundColor: Color.Transparent,
      cornerRadius: 24,
      width: '92%',
      maskColor: 'rgba(0, 0, 0, 0.22)',
      backgroundBlurStyle: Theme.dialogBlurStyle(), // r822 所有弹窗统一模糊背景
      systemMaterial: Theme.materialOrFallback()
    });
    this.detailsController.open();
  }

  @Builder
  private detailsDialogContent() {
    if (this.detailsFile) {
    Column({ space: 12 }) {
      Text('详细信息').fontSize(18).fontWeight(FontWeight.Bold).fontColor(Theme.text()).width('100%').textAlign(TextAlign.Start)
      Column({ space: 8 }) {
        Text(`文件名：${this.detailsFile!.name}`).fontSize(15).fontColor(Theme.text())
        Text(`文件大小：${formatSize(this.detailsFile!.size)}`).fontSize(15).fontColor(Theme.text())
        Text(`文件类型：${this.detailsFile!.kindLabel}`).fontSize(15).fontColor(Theme.text())
        Text(`所在位置：${this.locationLabelOf(this.detailsFile!)}`).fontSize(15).fontColor(Theme.text())
        Text(`路径：${this.detailsFile!.path}`).fontSize(14).fontColor(Theme.muted()).maxLines(3)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(`链接：${this.sourceUrlOf(this.detailsFile!).length > 0 ? maskUrlPassword(this.sourceUrlOf(this.detailsFile!)) : '（无原始下载链接）'}`)
          .fontSize(14).fontColor(Theme.muted()).maxLines(3).textOverflow({ overflow: TextOverflow.Ellipsis })
      }.alignItems(HorizontalAlign.Start).width('100%')
      Row({ space: 12 }) {
        // r751：「复制路径」换「复制链接」，且仅有原始链接时出现
        if (this.sourceUrlOf(this.detailsFile!).length > 0) {
          Button('复制链接').layoutWeight(1).border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(48).borderRadius(24).fontSize(15)
            /* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.dialogBtnBg()) /* r821 弹窗按钮白底 */.fontColor('#007AFF')
            .onClick(() => {
              this.copyLink(this.detailsFile!);
              this.detailsController?.close();
            })
        }
        // r894：华为官方 SaveButton 安全控件——图片/mp4/mov 显式保存到
        // 相册，点按临时授权免 WRITE_IMAGEVIDEO。r896 用户定颜色与
        // 「复制链接」一致（同 dialogBtnBg 半透明白底、蓝字蓝图标、
        // 同描边圆角字号）且两钮等宽 layoutWeight(1)；官方安全控件
        // 通用属性支持 backgroundColor/fontColor/iconColor/border。
        // 深色 dialogBtnBg alpha 仅 8% 低于系统强制不透明阈值 0x1a
        // （会被改成纯白实底），故深色底抬到 12% 白、字图改浅蓝
        // #66B2FF 保对比防授权校验判字图与背景相近；浅色与复制
        // 链接逐项同值。仍清晰可见不遮挡。
        if (this.detailsFile!.kind === FileKind.PHOTO ||
          this.detailsFile!.ext === 'mp4' || this.detailsFile!.ext === 'mov') {
          // SaveButtonAttribute 无 layoutWeight，外层 Row 等宽、内钮撑满
          Row() {
          SaveButton({
            icon: SaveIconStyle.FULL_FILLED,
            text: SaveDescription.SAVE,
            buttonType: ButtonType.Capsule
          })
            .width('100%')
            .height(48)
            .fontSize(15)
            .fontColor(Theme.isDark() ? '#66B2FF' : '#007AFF')
            .iconColor(Theme.isDark() ? '#66B2FF' : '#007AFF')
            .backgroundColor(Theme.isDark() ? 'rgba(255,255,255,0.12)' : Theme.dialogBtnBg())
            .borderWidth(1)
            .borderColor(Theme.controlBorder())
            .borderStyle(BorderStyle.Solid)
            .borderRadius(24)
            .onClick((_event: ClickEvent, result: SaveButtonOnClickResult) => {
              if (result !== SaveButtonOnClickResult.SUCCESS) {
                logWarn(`[r894] savebutton authorization result=${result}`);
                if (result !== SaveButtonOnClickResult.CANCELED_BY_USER) {
                  promptAction.showToast({ message: '保存授权失败' });
                }
                return;
              }
              const file: ListedFile = this.detailsFile!;
              const ctx: common.UIAbilityContext =
                getContext(this) as common.UIAbilityContext;
              MediaHelper.saveExplicitToGallery(ctx, file.path, file.name)
                .then((uri: string) => {
                  if (uri === 'exists') {
                    promptAction.showToast({ message: '已在相册中' });
                  } else if (uri.length > 0) {
                    promptAction.showToast({ message: '已保存到相册' });
                    this.detailsController?.close();
                  } else {
                    promptAction.showToast({ message: '保存到相册失败' });
                  }
                }).catch(() => {
                  promptAction.showToast({ message: '保存到相册失败' });
                });
            })
          }.layoutWeight(1).height(48)
        }
        // r290：「关闭」已按用户要求删除（与「取消」同属关闭类），关弹窗走点外侧/侧滑（autoCancel: true）
      }.width('100%').justifyContent(FlexAlign.SpaceAround)
    }.padding(16).width('100%')
    }
  }

  // ---------------- 长按菜单 ----------------

  /** r270：长按菜单定位用——各文件卡片的屏幕位置（onAreaChange 实测，key 为文件路径） */
  private fileItemAreas: Map<string, ItemArea> = new Map();

  /** r270：Area 里的坐标/尺寸（Length）转 vp 数字 */
  private areaNum(v: Length | undefined): number {
    return typeof v === 'number' ? v : 0;
  }

  /** r270：文件长按菜单的估算高度（vp）：4 项 × 48 + 分隔线 + 上下内边距 16（r292：文件名头已删，原 +28 去掉） */
  private fileMenuHeight(): number {
    // r335：长按菜单加「删除」成 5 项，项数同步（5 项 × 48 + 4 条分隔线 + 上下 padding 16），贴卡/翻转判定口径不变
    return 5 * 48 + 4 * 1 + 16;
  }

  /** r270：菜单弹出位置——左对齐卡片左缘、贴卡片下方；下方放不下改贴卡片上方；钳住不超屏 */
  private menuOffsetFor(area: ItemArea, menuH: number, MENU_W: number): MenuOffset { // r781：宽按文字自适应
    const GAP: number = 8;
    let sw: number = 366;
    let sh: number = 1000;
    try {
      const disp = display.getDefaultDisplaySync();
      if (disp.densityPixels > 0) {
        sw = disp.width / disp.densityPixels;
        sh = disp.height / disp.densityPixels;
      }
    } catch (e) {
      // 取不到屏幕尺寸就用默认值钳住
    }
    let dx: number = area.x;
    if (dx + MENU_W > sw - 8) {
      dx = sw - MENU_W - 8;
    }
    if (dx < 8) {
      dx = 8;
    }
    // r277：customStyle:false 时弹窗显示区排除顶部安全区，offset 原点比卡片的
    // 窗口坐标少 topInsetVp；锚点 y 与屏高先一起换算到弹窗坐标系再算，下贴/上翻
    // 的判断与最终 offset 用同一套坐标（判断结果与换算前等价）。
    const anchorY: number = area.y - this.topInsetVp;
    const limitH: number = sh - this.topInsetVp;
    let dy: number = anchorY + area.h + GAP;
    if (dy + menuH > limitH - 8) {
      dy = anchorY - menuH - GAP;
    }
    if (dy < 8) {
      dy = 8;
    }
    return { dx: dx, dy: dy };
  }

  private openMenu(file: ListedFile): void {
    this.menuFile = file;
    this.menuController?.close();
    const area: ItemArea | undefined = this.fileItemAreas.get(file.path);
    const alignment: DialogAlignment = area ? DialogAlignment.TopStart : DialogAlignment.Center;
    const labels: string[] = ['多选', '详细信息', '下载', '删除'];
    if (this.sourceUrlOf(file).length > 0) {
      labels.push('复制链接');
    }
    const menuW: number = calcMenuWidth(labels, false); // r781
    const off: MenuOffset = area ? this.menuOffsetFor(area, this.fileMenuHeight(), menuW) : { dx: 0, dy: 0 };
    const offset: Offset = { dx: off.dx, dy: off.dy };
    this.menuController = new CustomDialogController({
      builder: GlassDialog({
        showCancel: false, // r778：纯菜单/单选/信息窗无取消钮，点空白/返回/侧滑关闭
        alignStart: true,
        contentBuilder: () => {
          this.menuContent();
        },
        onDismiss: () => {
          this.menuFile = null;
        }
      }),
      alignment: alignment,
      // 弹窗位置固定：不随键盘起落避让位移（开始嗅探收键盘后不跳变）
      keyboardAvoidMode: KeyboardAvoidMode.NONE,
      openAnimation: { duration: 0 },
      closeAnimation: { duration: 0 },
      offset: offset,
      autoCancel: true, // r778：点空白关闭
      // r278：显式给窗口宽 240（= 内容卡宽）。SDK 文档：customStyle:false 且未设
      // 宽高时窗口宽按栅格自适应（约 334），卡片右边会挂一块空玻璃；设了宽按宽渲染。
      width: menuW, // r781：按文字自适应宽
      // r277：customStyle 必须为 false，系统背板（沉浸光感）才会渲染；r275 改
      // true 后菜单全透明。位置靠 alignStart + menuOffsetFor 的 topInsetVp 补偿。
      customStyle: false,
      backgroundColor: Color.Transparent,
      cornerRadius: 24,
      maskColor: 'rgba(0, 0, 0, 0.22)',
      backgroundBlurStyle: Theme.dialogBlurStyle(), // r822 所有弹窗统一模糊背景
      systemMaterial: Theme.materialOrFallback()
    });
    this.menuController.open();
  }

  @Builder
  private menuContent() {
    if (this.menuFile) {
    Column({ space: 0 }) {
      Button('多选').width('100%').height(42).fontSize(16).fontColor(Theme.text())
        .backgroundColor(Color.Transparent).borderRadius(0).border({ width: { bottom: 0.5 }, color: 'rgba(128,128,128,0.18)' }).onClick(() => {
          this.menuController?.close();
          this.multiSelect = true;
          if (!this.isSelected(this.menuFile!.path)) { this.toggleSelect(this.menuFile!.path); } // r894 长按进多选只加不反选
        })
            Button('详细信息').width('100%').height(42).fontSize(16).fontColor(Theme.text())
        .backgroundColor(Color.Transparent).borderRadius(0).border({ width: { bottom: 0.5 }, color: 'rgba(128,128,128,0.18)' }).onClick(() => {
          this.menuController?.close();
          // r343：与首页长按菜单同逻辑——一击直达文件详情弹窗。此前文件页签下先
          // push 'FileDetails' 中转列表页、要再长按一次点第二次「详细信息」才到
          // 真详情（用户报障），故去掉 tapMode 分支，两处入口统一走 openDetailsDialog。
          this.openDetailsDialog(this.menuFile!);
        })
            // r751：「复制路径」换「复制链接」，仅有原始链接时出现（菜单高仍按
      // 5 项估算，少一项时贴卡位置略保守）
      if (this.sourceUrlOf(this.menuFile!).length > 0) {
        Button('复制链接').width('100%').height(42).fontSize(16).fontColor(Theme.text())
          .backgroundColor(Color.Transparent).borderRadius(0).border({ width: { bottom: 0.5 }, color: 'rgba(128,128,128,0.18)' }).onClick(() => {
            this.menuController?.close();
            this.copyLink(this.menuFile!);
          })
              }
      Button('下载').width('100%').height(42).fontSize(16).fontColor(Theme.text())
        .backgroundColor(Color.Transparent).borderRadius(0).border({ width: { bottom: 0.5 }, color: 'rgba(128,128,128,0.18)' }).onClick(() => {
          this.menuController?.close();
          this.openDownloadConfig(this.menuFile!);
        })
            // r335：第五项「删除」（用户指定，加在「下载」下面）：样式照首页长按菜单
      // 「删除任务」一项——宽 100%、高 48、字号 16、透明底。r337：字色改红
      // Color.Red（用户 22:33 定，与删除确认弹窗的删除钮同款红；r335 的黑字口径
      // 作废）。点击关菜单后把选中集合设为仅该
      // 文件、走现有多选删除确认入口 openDeleteSelectedConfirm → deleteSelected
      // 全流程（任务文件引擎删 + 相册同步、散文件回收站/删除 + 相册同步，确认弹窗
      // 即 r333 的取消/删除双按钮款）；长按菜单只在非多选时弹出，不会冲掉进行中的多选。
      Button('删除').width('100%').height(42).fontSize(16).fontColor(Color.Red)
        .backgroundColor(Color.Transparent).borderRadius(0).border({ width: { bottom: 0.5 }, color: 'rgba(128,128,128,0.18)' }).onClick(() => {
          this.menuController?.close();
          // r751：单文件删除走独立待删快照，不覆盖多选集
          this.openDeleteSelectedConfirm([this.menuFile!.path]);
        })
    }.padding({ top: 6, bottom: 6 }).width('100%')
    }
  }

  // ---------------- 下载配置弹窗 ----------------

  /** 打开下载配置：没有原始链接就提示，不开弹窗 */
  private openDownloadConfig(file: ListedFile): void {
    const url: string = this.sourceUrlOf(file);
    if (url.length === 0) {
      promptAction.showToast({ message: '找不到原始下载链接，无法重新下载' });
      return;
    }
    this.configFile = file;
    this.configFileName = file.name;
    this.configUrl = url;
    this.configController?.close();
    this.configController = new CustomDialogController({
      builder: GlassDialog({
        showCancel: false, // r779：无取消钮，点空白/侧滑取消
        contentBuilder: () => {
          this.downloadConfigContent();
        },
        onDismiss: () => {
          this.configFile = null;
        }
      }),
      alignment: DialogAlignment.Center,
      keyboardAvoidMode: KeyboardAvoidMode.NONE,
      openAnimation: { duration: 0 },
      closeAnimation: { duration: 0 },
      autoCancel: true,
      onWillDismiss: (action: DismissDialogAction) => { if (action.reason === DismissReason.PRESS_BACK) { action.dismiss(); } }, // r778：侧滑/返回关闭，点空白不关
      customStyle: false,
      backgroundColor: Color.Transparent,
      cornerRadius: 24,
      width: '92%',
      maskColor: 'rgba(0, 0, 0, 0.22)',
      backgroundBlurStyle: Theme.dialogBlurStyle(), // r822 所有弹窗统一模糊背景
      systemMaterial: Theme.materialOrFallback()
    });
    this.configController.open();
  }

  @Builder
  private downloadConfigContent() {
    if (this.configFile) {
    Column({ space: 12 }) {
      Row() {
        Text('下载配置').fontSize(18).fontWeight(FontWeight.Bold).fontColor(Theme.text()).layoutWeight(1)
        // r290：标题栏 ✕ 已按用户要求删除，关弹窗走点外侧/侧滑（本弹窗 autoCancel: true）
      }.width('100%')
      Column({ space: 8 }) {
        Text('文件信息').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text())
        Text('文件名').fontSize(14).fontColor(Theme.muted())
        TextInput({ text: this.configFileName }).height(44).borderRadius(12).padding({ left: 12, right: 12 })
          .backgroundColor(Theme.inputBg()).fontColor(Theme.text())
          .onChange((v: string) => {
            this.configFileName = v;
          })
        Row() {
          Text('文件大小').fontSize(14).fontColor(Theme.muted()).layoutWeight(1)
          Text(formatSize(this.configFile!.size)).fontSize(14).fontColor(Theme.text())
        }
        Row() {
          Text('断点续传').fontSize(14).fontColor(Theme.muted()).layoutWeight(1)
          // r751：源站是否支持断点续传此处无从得知，不再固定显示「支持」
          Text('未知').fontSize(14).fontColor(Theme.muted())
        }
        Row() {
          Text('内容类型').fontSize(14).fontColor(Theme.muted()).layoutWeight(1)
          Text(FileLister.contentTypeOf(this.configFile!.ext)).fontSize(14).fontColor(Theme.text())
        }
      }.alignItems(HorizontalAlign.Start).width('100%')
        .padding(12).backgroundColor(Theme.rowBg()).borderRadius(16)
      Column({ space: 8 }) {
        Text('下载配置').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text())
        Row() {
          Text(`分片大小：${SettingsStore.getInstance().aria2MinSplitSizeMB}MB`).fontSize(14).fontColor(Theme.text())
        }
      }.alignItems(HorizontalAlign.Start).width('100%')
        .padding(12).backgroundColor(Theme.rowBg()).borderRadius(16)
      Button('立即下载').width('100%').height(48).borderRadius(24).fontSize(16)
        .backgroundColor('#007AFF').fontColor(Color.White)
        .onClick(() => {
          this.confirmDownloadConfig();
        })
    }.padding(16).width('100%')
    }
  }

  private async confirmDownloadConfig(): Promise<void> {
    const file: ListedFile | null = this.configFile;
    const url: string = this.configUrl;
    const name: string = this.configFileName.trim();
    if (!file || url.length === 0 || name.length === 0) {
      return;
    }
    this.configController?.close();
    const ctx = getContext(this) as common.UIAbilityContext;
    let taskId: string;
    try {
      const task = await this.engine.addTask(url, name, undefined, undefined,
        undefined, undefined, undefined, undefined, ctx);
      taskId = task.id;
    } catch (e) {
      promptAction.showToast({ message: `新建下载失败: ${(e as Error).message || ''}` });
      return;
    }
    // r751：建任务与启动分开报错，启动落定才提示已开始（原先启动失败被吞）
    try {
      await this.engine.startTask(taskId);
      promptAction.showToast({ message: '已开始下载' });
    } catch (e) {
      promptAction.showToast({ message: `启动下载失败: ${(e as Error).message || ''}` });
    }
  }

  // ---------------- 底部操作条（分享 / 另存为 / 删除） ----------------

  /** 分享选中的文件（r282：ShareKit 系统分享面板，原手拼 sendData Want 已换掉；失败时提示；
   * r346：组装选中文件后转调 shareFiles 核心，本函数行为不变） */
  private async shareSelected(): Promise<void> {
    if (this.selectedPaths.length === 0) {
      return;
    }
    const files: ListedFile[] = [];
    for (const p of this.selectedPaths) {
      const f: ListedFile | undefined = this.files.find((x: ListedFile) => x.path === p);
      if (f) {
        files.push(f);
      }
    }
    await this.shareFiles(files);
  }

  /**
   * r346：分享核心（shareSelected 与文件行左滑单文件分享共用）：按给定文件组
   * SharedRecord 并调起 ShareKit 面板——多条 BATCH、单条 SINGLE、失败 toast
   * 「分享失败」，与 r282 起 shareSelected 的原实现逐字一致。
   */
  private async shareFiles(files: ListedFile[]): Promise<void> {
    if (files.length === 0) {
      return;
    }
    const ctx = getContext(this) as common.UIAbilityContext;
    const records: systemShare.SharedRecord[] = [];
    for (const f of files) {
      records.push({
        utd: MediaHelper.shareUtdOfFileName(f.name),
        label: MediaHelper.shareLabelOfFileName(f.name),
        uri: MediaHelper.toShareUri(f.path),
        title: f.name
      });
    }
    if (records.length === 0) {
      return;
    }
    try {
      const data: systemShare.SharedData = new systemShare.SharedData(records[0]);
      for (let i = 1; i < records.length; i++) {
        data.addRecord(records[i]);
      }
      const controller: systemShare.ShareController = new systemShare.ShareController(data);
      await controller.show(ctx, {
        selectionMode: records.length > 1 ? systemShare.SelectionMode.BATCH : systemShare.SelectionMode.SINGLE
      });
    } catch (e) {
      promptAction.showToast({ message: '分享失败' });
    }
  }

  /** 另存为：一次保存选择器选目录批量另存 */
  private async saveAsSelected(): Promise<void> {
    if (this.selectedPaths.length === 0) {
      return;
    }
    const ctx = getContext(this) as common.UIAbilityContext;
    const items: SavePickerItem[] = [];
    for (const p of this.selectedPaths) {
      const f: ListedFile | undefined = this.files.find((x: ListedFile) => x.path === p);
      if (f) {
        items.push({ filePath: f.path, fileName: f.name });
      }
    }
    const results: boolean[] = await MediaHelper.exportManyViaSavePicker(ctx, items);
    const done: number = results.filter((r: boolean) => r).length;
    promptAction.showToast({
      message: done > 0 ? `已另存 ${done} 个文件` : '另存未完成'
    });
  }

  @Builder
  private deleteSelectedConfirmContent(n: number, label: string = '文件') {
    Column({ space: 12 }) {
      Text('删除文件').fontSize(18).fontWeight(FontWeight.Bold).fontColor(Theme.text()).width('100%').textAlign(TextAlign.Start)
      // r830：确认文案按文件类型（全安装包报安装包，不出现图片/视频字样）
      Text(`确定要删除选中的 ${n} 个${label}吗？`).fontSize(15).fontColor(Theme.text())
      Row({ space: 12 }) {
        // r783：删除/清空确认类恢复取消钮，与删除等宽；点空白不关、侧滑关
        Button('取消').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).layoutWeight(1).height(48).borderRadius(24).fontSize(15)
          /* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.dialogBtnBg()) /* r821 弹窗按钮白底 */.fontColor(Theme.text())
          .onClick(() => {
            this.confirmController?.close();
          })
        Button('删除').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).layoutWeight(1).height(48).borderRadius(24).fontSize(15)
          /* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.dialogBtnBg()) /* r821 弹窗按钮白底 */.fontColor(Color.Red)
          .onClick(() => {
            const paths: string[] = this.pendingDeletePaths.slice();
            const batch: boolean = this.pendingDeleteBatch;
            this.confirmController?.close();
            this.deleteSelected(paths, batch);
          })
      }.width('100%')
    }.padding(16).width('100%').backgroundColor(Color.Transparent).borderRadius(24) // r824 撤 r802 实底：控制器材质+模糊背板透出
  }

  /**
   * 删除确认：不带参 = 多选批量删（快照当前选中集）；带参 = 单文件删
   * （长按菜单/左滑，独立快照不覆盖多选集）。对应下载任务的一并删任务记录。
   */
  private openDeleteSelectedConfirm(paths?: string[]): void {
    const target: string[] = paths !== undefined ? paths.slice() : this.selectedPaths.slice();
    if (target.length === 0) {
      return;
    }
    this.confirmController?.close();
    this.pendingDeletePaths = target;
    this.pendingDeleteBatch = paths === undefined;
    const gen: number = ++this.pendingDeleteGen;
    const n: number = target.length;
    const label: string = MediaHelper.deleteTypeLabel(target);
    this.confirmController = new CustomDialogController({
      builder: GlassDialog({
        showCancel: false, // 内容自带取消+删除行
        contentBuilder: () => {
          this.deleteSelectedConfirmContent(n, label);
        },
        onDismiss: () => {
          if (gen === this.pendingDeleteGen) {
            this.pendingDeletePaths = [];
            this.pendingDeleteBatch = false;
          }
        }
      }),
      alignment: DialogAlignment.Center,
      // 弹窗位置固定：不随键盘起落避让位移（开始嗅探收键盘后不跳变）
      keyboardAvoidMode: KeyboardAvoidMode.NONE,
      openAnimation: { duration: 0 },
      closeAnimation: { duration: 0 },
      autoCancel: true,
      onWillDismiss: (action: DismissDialogAction) => { if (action.reason === DismissReason.PRESS_BACK) { action.dismiss(); } }, // r778：侧滑/返回关闭，点空白不关
      customStyle: false,
      backgroundColor: Color.Transparent,
      cornerRadius: 24,
      width: '92%',
      maskColor: 'rgba(0, 0, 0, 0.22)',
      backgroundBlurStyle: Theme.dialogBlurStyle(), // r822 所有弹窗统一模糊背景
      systemMaterial: Theme.materialOrFallback()
    });
    this.confirmController.open();
  }

  /**
   * r751：删除执行——逐项统计成功/失败/跳过并如实汇总提示。相册副本
   * 未删掉的文件整条保留（文件+任务记录都不删）；任务文件走引擎
   * deleteTask 并核对结果，散文件移回收站，回收站失败不再无条件降级
   * 永久删除（计失败保留，防误删不可恢复）。批量删收尾清选中退多选，
   * 单文件删不动多选态。
   */
  private async deleteSelected(paths: string[], batch: boolean): Promise<void> {
    if (paths.length === 0 || this.deleteInFlight) {
      return;
    }
    this.deleteInFlight = true;
    // r894：确认即乐观摘行+退多选（照首页），失败/保留项收尾恢复；
    // 删除期间 in-flight 守卫防重复操作并发第二轮
    const pathSet: Set<string> = new Set<string>(paths);
    const removedSnapshot: ListedFile[] = this.files.filter((f: ListedFile) => pathSet.has(f.path));
    this.files = this.files.filter((f: ListedFile) => !pathSet.has(f.path));
    if (batch) {
      this.multiSelect = false;
    }
    this.syncFilterSegmentTexts();
    this.publishFilterCounts();
    // r618：先删相册副本，未删掉（弹窗取消等）的路径整条保留（文件+任务
    // 记录都不删），保证相册与软件内状态一致；其余照常删除。
    // r894：照首页先查「相册同步删除」开关，关时不删相册副本
    let galleryFailed: string[] = [];
    const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
    if (MediaHelper.getGallerySyncDeleteEnabled(ctx)) {
      // r946：相册映射按任务 filePath 建键，展示公共副本时只传展示路径
      // 查不到映射会漏删相册且无提示；展开为任务全部已知路径再删，
      // 失败路径映射回展示路径整条保留
      const expanded: string[] = [];
      const ownerOf: Map<string, string> = new Map<string, string>();
      for (const p of paths) {
        for (const kp of this.knownPathsForDelete(p)) {
          if (!ownerOf.has(kp)) {
            ownerOf.set(kp, p);
            expanded.push(kp);
          }
        }
      }
      try {
        const res = await MediaHelper.deleteGalleryCopies(expanded, ctx);
        const failedSet: Set<string> = new Set<string>();
        for (const fp of res.failedPaths) {
          failedSet.add(ownerOf.get(fp) ?? fp);
        }
        galleryFailed = Array.from(failedSet);
        if (expanded.length > paths.length) {
          logInfo(`[r946] 文件页相册删除展开路径 ${paths.length}->${expanded.length} failed=${galleryFailed.length}`);
        }
      } catch (e) {
        galleryFailed = paths.slice();
      }
    }
    const deletable: string[] = paths.filter((p: string) => galleryFailed.indexOf(p) < 0);
    let deleted: number = 0;
    const deletedPaths: string[] = []; // r831 已删路径（乐观摘行+缓存作废用）
    let failed: number = 0;
    let skipped: number = 0;
    const failedPaths: string[] = [];
    const skippedPaths: string[] = [];
    for (const p of deletable) {
      const f: ListedFile | undefined = removedSnapshot.find((x: ListedFile) => x.path === p);
      if (!f) {
        skipped++;
        skippedPaths.push(p);
        continue;
      }
      const file: ListedFile = f;
      // r367：任务匹配按完整路径（文件名不是身份键，见旧注）——命中走
      // 引擎 deleteTask（删记录 + 删磁盘文件 + emitRemoved 同步首页）
      const task = this.taskForDeletePath(file.path); // r946 含产物记录匹配
      if (task) {
        try {
          const residual: string = await this.engine.deleteTask(task.id);
          if (residual.length > 0) {
            failed++;
            failedPaths.push(p);
            logWarn(`文件页删除残留 path=${p}: ${residual}`);
          } else {
            deleted++;
            deletedPaths.push(p);
          }
        } catch (e) {
          failed++;
          failedPaths.push(p);
          logWarn(`文件页删除任务失败 path=${p}: ${(e as Error).message || ''}`);
        }
      } else {
        // 散文件移系统回收站（可恢复）；失败计失败保留，不降级永久删除。
        // 目标已不存在（临时文件已被清理/外部删除，列表是旧快照）按
        // 已删除处理并靠下方 refresh 刷新列表，不报错不计失败。
        let exists: boolean = true;
        try {
          exists = fs.accessSync(p);
        } catch (e) {
          exists = false;
        }
        if (!exists) {
          deleted++;
          deletedPaths.push(p);
          logInfo(`文件页删除目标已不存在，按已删除处理 path=${p}`);
        } else {
          try {
            await fileManagerService.deleteToTrash(MediaHelper.toDocumentUri(p));
            deleted++;
          deletedPaths.push(p);
          } catch (e) {
            const msg: string = (e as Error).message || '';
            if (msg.toLowerCase().includes('no such file')) {
              deleted++;
          deletedPaths.push(p);
              logInfo(`文件页移回收站时目标已不存在，按已删除处理 path=${p}`);
            } else {
              failed++;
              failedPaths.push(p);
              logWarn(`文件页移回收站失败 path=${p}: ${msg}`);
            }
          }
        }
      }
    }
    if (deletedPaths.length > 0 || skipped > 0) {
      // r831：散文件删走回收站不经引擎脏标记，原 refresh() 命中
      // FileLister 内存缓存，已删行残影留到重启才消失。先乐观摘行
      // （同帧消失、不等扫描）+ 作废缓存，再强制真扫对账
      const gone: Set<string> = new Set<string>(deletedPaths);
      this.files = this.files.filter((f: ListedFile) => !gone.has(f.path));
      for (const p of deletedPaths) {
        this.fileItemAreas.delete(p);
      }
      FileLister.invalidateCache();
      this.syncFilterSegmentTexts();
      this.publishFilterCounts();
    }
    // r894：保留项（相册未删/删除失败）恢复行与选中可重试；skipped
    // 算已处理摘除，不卡空多选。用户已新选时不覆盖其选中集
    const keptPaths: string[] = galleryFailed.concat(failedPaths);
    const keptSet: Set<string> = new Set<string>(keptPaths);
    const restoreRows: ListedFile[] = removedSnapshot.filter((f: ListedFile) =>
      keptSet.has(f.path) && !this.files.some((x: ListedFile) => x.path === f.path));
    if (restoreRows.length > 0) {
      this.files = restoreRows.concat(this.files);
    }
    const processedSet: Set<string> = new Set<string>(deletedPaths.concat(skippedPaths));
    this.selectedPaths = this.selectedPaths.filter((p: string) => !processedSet.has(p));
    if (batch && keptPaths.length > 0 && !this.multiSelect &&
      this.selectedPaths.filter((p: string) => !keptSet.has(p)).length === 0) {
      this.selectedPaths = keptPaths.slice();
      this.multiSelect = true;
    }
    if (batch && this.selectedPaths.length === 0) {
      this.multiSelect = false;
    }
    this.allSelected = this.isAllSelected();
    this.publishMsBarCounts();
    try {
      await this.refresh(true); // r831 删除后强制真扫，不吃缓存
    } finally {
      this.deleteInFlight = false;
    }
    let message: string = `已删除 ${deleted} 个文件`;
    if (failed > 0) {
      message += `，${failed} 个失败`;
    }
    if (skipped > 0) {
      message += `，${skipped} 个跳过`;
    }
    if (galleryFailed.length > 0) {
      message += `；相册副本未删除，已保留 ${galleryFailed.length} 个文件`;
    }
    promptAction.showToast({ message: message });
  }

  // ---------------- 渲染 ----------------

  /** r406：chip() 自绘筛选片删除——筛选改 SegmentButton（见 build 的
   * 分段行与 filterSegmentOptions 字段注），计数改走选项原地改字。 */

  /** r282：为列表里非图片文件的类型预取系统图标（FileManagerServiceKit.getFileIcon，按 UTD 缓存一份） */
  private loadFileIcons(list: ListedFile[]): void {
    const utds: Set<string> = new Set<string>();
    for (const f of list) {
      // r751：照片/视频走缩略图、音频走类型砖，都不再取系统图标
      if (f.kind === FileKind.PHOTO || f.kind === FileKind.VIDEO || f.kind === FileKind.AUDIO) {
        continue;
      }
      // r782：安装包不取系统图标（.hap 系统返问号文档图标），走 fileTileSymbol 的 install
      if (MediaHelper.isInstallFile(f.name)) {
        continue;
      }
      utds.add(utdOfFileName(f.name));
    }
    utds.forEach((utd: string) => {
      if (this.iconRequested.has(utd)) {
        return;
      }
      this.iconRequested.add(utd);
      fileManagerService.getFileIcon(utd).then((icon: string | Resource) => {
        // 返回值是 Resource 或 base64 字符串：字符串补成 data URI 供 Image 显示；空字符串视为没取到
        let src: string | Resource | undefined = undefined;
        if (typeof icon === 'string') {
          if (icon.length > 0) {
            src = icon.startsWith('data:') ? icon : `data:image/png;base64,${icon}`;
          }
        } else {
          src = icon;
        }
        if (src !== undefined) {
          const next: Record<string, string | Resource> = {};
          for (const k of Object.keys(this.fileIcons)) {
            next[k] = this.fileIcons[k];
          }
          next[utd] = src;
          this.fileIcons = next;
        }
      }).catch(() => {
        // 取不到系统图标：卡片回退原类型字形，不再重试
      });
    });
  }

  /** r282：系统文件图标的底框（图标经参数传入并在内部判空，绕开 @Builder 不能写局部变量的限制） */
  @Builder
  private sysIconBox(icon: string | Resource | undefined) {
    if (icon !== undefined) {
      Stack() {
        Row().width(56).height(56).borderRadius(12)
          .backgroundColor(Theme.isDark() ? '#262629' : '#E9E9EB')
        Image(icon).width(36).height(36).objectFit(ImageFit.Contain)
      }.width(56).height(56)
    }
  }

  /** r342：类型符号砖（照片/视频共用，与首页任务卡的视频砖同款处理）：
   * 浅灰圆角砖 + 居中蓝色填充符号；符号 32 ≈ 砖 56 的六成（同参考图比例） */
  @Builder
  private kindTile(icon: Resource) {
    Stack() {
      Image(icon).width(56).height(56).objectFit(ImageFit.Cover)
    }.width(56).height(56).borderRadius(12).clip(true).alignContent(Alignment.Center)
  }

  @Builder
  private fileIcon(file: ListedFile) {
    if (file.kind === FileKind.PHOTO) {
      // r751：照片显示真缩略图（FileThumbnail，未生成/失败回退 picture_fill 砖）
      FileThumbnail({
        path: file.path,
        fileSize: file.size,
        mtime: file.mtime,
        kind: ThumbKind.PHOTO,
        icon: $r('app.media.file_image')
      })
    } else if (file.kind === FileKind.VIDEO) {
      // r751：视频显示真缩略图（回退 video_fill 砖，与首页任务卡同款）
      FileThumbnail({
        path: file.path,
        fileSize: file.size,
        mtime: file.mtime,
        kind: ThumbKind.VIDEO,
        icon: $r('app.media.file_video')
      })
    } else if (file.kind === FileKind.AUDIO) {
      // r751：音频改官方音乐符号砖（原 '♫' 文字字形退役）
      this.kindTile($r('app.media.file_audio'))
    } else {
      // r787：全格式统一 fileTileSymbol——系统 getFileIcon 对 zip 等返问号
      // 文档图标盖过压缩包符号（截图27571），不再优先系统图标
      this.kindTile(MediaHelper.fileTileIcon(file.name)) // r875 全格式新图标
    }
  }

  /** r305：选择圈与首页 HomeTab 任务卡逐字同构（官方 SymbolGlyph 24px：选中蓝
   * checkmark_circle_fill / 未选 muted 空心 circle），替代手拼蓝盘 + 文字 ✓——
   * 用户对比指两页的勾不一样（大小/勾形/圈线都不同） */
  @Builder
  private selectCircle(selected: boolean) {
    if (selected) {
      SymbolGlyph($r('sys.symbol.checkmark_circle_fill')).fontSize(24).fontColor(['#007AFF'])
    } else {
      SymbolGlyph($r('sys.symbol.circle')).fontSize(24).fontColor([Theme.muted()])
    }
  }

  /** r406：操作条三构建器（actionBarCount / actionBarWithSelection /
   * multiSelectActionBar）删除——操作条改由 promptAction 自定义弹窗承载
   * （内容组件 MultiSelectBarDialog；r407 起材质挂内容胶囊本体，弹窗
   * 选项不带 systemMaterial），本组件只负责按多选态开/关弹窗、发布
   * 计数与消费三钮动作信号。 */

  /** r348：左滑单钮（用户对照奇妙下载文件页截图更正 r346 的矩形色块：改为
   * 圆形纯图标钮——白色 Symbol 居中、无文字标签）
   * r350：按奇妙下载截图实测改小——直径 56 → 43、字形 24 → 20
   * （钮距 space 同步 12 → 14，见 fileSwipeEndActions；右距 8 不变）
   * r352：end 行加左内边距 16（原只有右 8）——真机截图里首圆（绿）几乎贴住
   * 卡片右缘/尾随文件夹钮，用户报「靠太近了」；首页同改（见 HomeTab） */
  @Builder
  private swipeCircleButton(bgColor: string, icon: Resource, onTap: () => void) {
    Column() {
      SymbolGlyph(icon).fontSize(20).fontColor([Color.White])
    }.width(43).height(43).borderRadius(21.5)
    .justifyContent(FlexAlign.Center).alignItems(HorizontalAlign.Center)
    .backgroundColor(bgColor).onClick(onTap)
  }

  /**
   * r346 建、r348 改形：文件行左滑露出的三钮（绿分享 / 蓝详细信息 / 红删除，
   * 左→右照奇妙下载文件页截图）：分享走 shareFiles 单文件（与多选分享同一
   * ShareKit 核心）、详情走 openDetailsDialog、删除照 r335 长按菜单「删除」
   * 的单文件口径（selectedPaths 设为仅该文件 → openDeleteSelectedConfirm
   * 确认全流程）。r348 形态改圆钮：三圆等距（r350 改 space 14）浮于行右、纵向居中，
   * 不再贴齐成色块；多选时 ListItem 的 swipeAction 传空对象 {} 不启用
   * （挂载处判断，同首页 r268）。
   */
  @Builder
  private fileSwipeEndActions(file: ListedFile) {
    Row({ space: 14 }) {
      this.swipeCircleButton('#34C759', $r('sys.symbol.share'), () => {
        this.shareFiles([file]);
      })
      this.swipeCircleButton('#007AFF', $r('sys.symbol.info_circle_fill'), () => {
        this.openDetailsDialog(file);
      })
      this.swipeCircleButton('#FF0000', $r('sys.symbol.trash_fill'), () => {
        this.openDeleteSelectedConfirm([file.path]);
      })
    }.height('100%').alignItems(VerticalAlign.Center).padding({ left: 16, right: 8 })
  }

  /** r304：芯片计数现算——与下方列表同读 this.files（单一数据源），
   * 替代 r264 的 @State 快照（快照在真机上会停在 0 与列表脱节）。
   * r323：调用点改在 chip() builder 内部（参数式传值在真机上不刷新，见 chip 处注释） */
  private kindCounts(): FileKindCounts {
    return FileLister.countByKind(this.files);
  }

  /** r424：搜索行本体（原 build 内联行抽出为构建器，代码逐项不变）。
   * inList=false（根列形态：详细信息页恒用、页签形态的加载/空态分支也用）
   * 与旧版一致；inList=true（页签形态作 List 首部条目）时去掉自有横向与
   * 竖向 padding——横向 16 由 List padding 承担、行距由 List space 8
   * 给出（HomeTab r422 同式），行内几何与 r417 点按激活制原样保留。
   * r425：页签形态曾改由钉顶玻璃头部区以 inList=false 调用本行；
   * r427：玻璃带删除、页签形态的两行改住宿主标题栏（MainTabs 的
   * filesBarBottom 另有同源一份），本行自此只剩详细信息页形态
   * （inList=false）一个调用点，inList=true 分支保留备回退 */
  @Builder
  private filesSearchRow(inList: boolean) {
    // 搜索框（文件名过滤，带清除 ✕）
    Row({ space: 8 }) {
      if (this.searchReady) {
        Toggle({ type: ToggleType.Button, isOn: $$this.searchToggleOn }) {
          TextInput({ placeholder: '搜索文件名', text: this.keyword }).height(40).borderRadius(20)
            .id('filesSearchInput')
            .padding({ left: 16, right: 12 }).width('100%')
            .backgroundColor(Color.Transparent).border({ width: 0 })
            .placeholderColor('#8E8E93').fontColor(Theme.text())
            .onChange((value: string) => {
              this.keyword = value;
              this.onVisibleSetChanged();
            })
        }.layoutWeight(1).height(40).borderRadius(20)
        .selectedColor(Color.Transparent).backgroundColor(Color.Transparent)
        .systemMaterial(Theme.barMaterial())
        .onChange(() => { this.searchToggleOn = false; })
        .priorityGesture(PanGesture({ fingers: 1, direction: PanDirection.Horizontal, distance: 12 }))
      } else {
        // r417：占位行——与真框同几何、同底色，不可聚焦；点按即激活：
        // 挂真框后约 50ms 显式把焦点给它（focusControl.requestFocus
        // 按组件 id 派发、下一帧生效，50ms 是等真框挂载落位），用户
        // 点按意图明确、此时键盘升起是对的。有关键词时照样显示关键
        // 词与右侧 ✕（✕ 在本 if 之外，不受影响）
        Toggle({ type: ToggleType.Button, isOn: $$this.searchToggleOn }) {
          Row() {
            Text(this.keyword.length > 0 ? this.keyword : '搜索文件名').fontSize(16)
              .fontColor(this.keyword.length > 0 ? Theme.text() : '#8E8E93')
          }.height(40).padding({ left: 16, right: 12 }).width('100%')
          .alignItems(VerticalAlign.Center)
        }.layoutWeight(1).height(40).borderRadius(20)
        .selectedColor(Color.Transparent).backgroundColor(Color.Transparent)
        .systemMaterial(Theme.barMaterial())
        .onChange((isOn: boolean) => {
          this.searchToggleOn = false;
          if (isOn) {
            this.searchReady = true;
            setTimeout(() => {
              focusControl.requestFocus('filesSearchInput');
            }, 50);
            logInfo('文件页搜索框已点按激活（Toggle 宿主）');
          }
        })
        .priorityGesture(PanGesture({ fingers: 1, direction: PanDirection.Horizontal, distance: 12 }))
      }
      if (this.keyword.length > 0) {
        Toggle({ type: ToggleType.Button, isOn: $$this.searchClearToggleOn }) {
          Text('✕').fontSize(14).fontColor(Theme.text())
        }.width(36).height(36).borderRadius(18)
        .selectedColor(Color.Transparent).backgroundColor(Color.Transparent)
        .border({ width: 1, color: Theme.controlBorder() })
        .systemMaterial(Theme.barMaterial())
        .onChange((isOn: boolean) => {
          this.searchClearToggleOn = false;
          if (isOn) {
            this.keyword = '';
            this.onVisibleSetChanged();
          }
        })
      }
    }.padding({ left: inList ? 0 : 16, right: inList ? 0 : 16, top: inList ? 0 : 8, bottom: inList ? 0 : 8 }).width('100%')
  }

  /** r424：筛选分段行本体（原 build 内联行抽出，理由同 filesSearchRow；
   * inList 的 padding 取舍同上）。r427：调用点只剩详细信息页形态，
   * 理由同 filesSearchRow 的 r427 注 */
  @Builder
  private filterPillsRow(inList: boolean) {
    // r406：筛选改 SegmentButton capsule（代自绘 chip，计数走选项原地
    // 改字，选中黑底白字——见 filterSegmentOptions 字段注；材质在内容区
    // 的渲染属真机待验）。行 padding 与原 chip 行逐字一致。
    Row() {
      Toggle({ type: ToggleType.Button, isOn: $$this.filterSegmentToggleOn }) {
        SegmentButton({
          options: this.filterSegmentOptions,
          selectedIndexes: $filterSegmentIndexes,
          onItemClicked: (index: number) => {
            this.onFilterSegmentClicked(index);
          }
        }).width('100%').height(36)
      }.width('100%').height(36).borderRadius(18)
      .selectedColor(Color.Transparent).backgroundColor(Color.Transparent)
      .systemMaterial(Theme.barMaterial())
      .onChange(() => { this.filterSegmentToggleOn = false; })
      .priorityGesture(PanGesture({ fingers: 1, direction: PanDirection.Horizontal, distance: 12 }))
    }.padding({ left: inList ? 0 : 16, right: inList ? 0 : 16, bottom: inList ? 0 : 8 }).width('100%')
  }

  /** r448：多选拖选条带——列表右缘 64vp 透明覆盖列（仅多选态挂载，
   * 与 List 同 Stack 叠放、右对齐正盖选择圈列，与 HomeTab 同构）：
   * 条带内的触摸全归它——点按切换点中行、纵向拖动走滑动多选；
   * 条带外拖动一律是列表本体的原生滚动，多选与滚动自此共存。
   * Tap 与 Pan 以 Exclusive 手势组仲裁：移动超 5vp 由 Pan 接管、
   * Tap 取消；原地抬手则 Tap 命中，不会双触发 */
  @Builder
  private dragSelStrip() {
    Column()
      .width(64) // r832 收回右缘勾选列（推翻 r804 整行刷选）：主体/尾部下滑归原生滚动，照系统文件管理分区
      .height('100%')
      .backgroundColor(Color.Transparent)
      .onTouch((event: TouchEvent) => {
        if (event.type === TouchType.Down && event.touches.length > 0) {
          this.dragSelTouchDownY = event.touches[0].windowY;
        }
      })
      .priorityGesture(
        GestureGroup(GestureMode.Exclusive,
          TapGesture({ count: 1 })
            .onAction((event: GestureEvent) => {
              if (event.fingerList.length > 0) {
                this.dragSelTapToggle(event.fingerList[0].globalY);
              }
            }),
          PanGesture({ fingers: 1, direction: PanDirection.Vertical, distance: 5 })
            .onActionStart((event: GestureEvent) => {
              if (event.fingerList.length > 0) {
                this.dragSelBegin(event.fingerList[0].globalY);
              }
            })
            .onActionUpdate((event: GestureEvent) => {
              if (event.fingerList.length > 0) {
                this.dragSelMove(event.fingerList[0].globalY);
              }
            })
            .onActionEnd(() => {
              this.dragSelFinish();
            })
            .onActionCancel(() => {
              this.dragSelFinish();
            })
        )
      )
  }

  /** r789 单档内容页（当前/相邻共用）；r853 列表直读 this.filter，Builder 按值传参 kind 不刷新 */
  @Builder
  private filePane(kind: string, paneScroller: Scroller, isCurrent: boolean) {
    Column() {
  // 文件列表
  if (this.loading && isCurrent) {
    // r427：页签形态以栏总高（barTopInset，已含栏内两行）占位，
    // 文案起始位与 r426（栏高 + 玻璃带实高）逐项等值
    if (this.barTopInset > 0) {
      Column().width('100%').height(this.barTopInset)
    }
    Text('加载中…').textAlign(TextAlign.Center).layoutWeight(1).fontColor(Theme.text())
  } else if (this.visibleFiles().length === 0) {
    if (this.barTopInset > 0) {
      Column().width('100%').height(this.barTopInset)
    }
    Text(this.files.length === 0 ? '还没有文件，去下载点东西吧' : '没有匹配的文件')
      .textAlign(TextAlign.Center).layoutWeight(1).padding(24).fontColor(Theme.text())
  } else {
    // r751：下拉刷新（Refresh 包列表，刷新落定复位 pulling）
    Refresh({ refreshing: $$this.pulling }) {
    // r448：列表与拖选条带同 Stack 叠放（条带见 dragSelStrip，
    // 仅多选态挂载、右对齐覆盖选择圈列）
    Stack({ alignContent: Alignment.End }) {
    List({ space: 8, scroller: paneScroller }) {
      if (this.barTopInset > 0) {
        // r427：List 顶到组件顶（y=0）钻宿主标题栏之下滚动；首占位
        // 高 = barTopInset − 8：占位 + List space 8 后首卡顶缘正落
        // 栏底（barTopInset 已含栏内搜索/分段两行高），与 r426 静止
        // 几何（旧栏高 + 玻璃带实高）逐项等值
        ListItem() {
          Column().width('100%').height(this.barTopInset - 8)
        }
      }
      // r304：key 必须带上选中态与搜索命中态——ForEach 按 key 缓存条目视图，key 只用 path 时
      // selectedPaths / keyword 变化不会重跑条目构建，全选后卡片的选择圈停在空心（真机录屏证实，
      // 计数条靠 r287 的分支重建才对得上）；key 随状态变，条目即按新状态重建
      ForEach(this.visibleFiles(), (file: ListedFile) => {
        ListItem() {
          Row({ space: 12 }) {
            this.fileIcon(file)
            Column({ space: 4 }) {
              Text(file.name).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                .fontSize(15)
                .fontColor(this.isMatched(file) ? '#007AFF' : Theme.text())
              Text(file.folderLabel.length > 0
                ? `${formatSize(file.size)} · ${file.folderLabel}`
                : formatSize(file.size)).fontSize(13).fontColor(Theme.muted())
            }.layoutWeight(1).alignItems(HorizontalAlign.Start)
            if (this.multiSelect) {
              if (this.isSelected(file.path)) {
                SymbolGlyph($r('sys.symbol.checkmark_circle_fill')).fontSize(24).fontColor(['#007AFF'])
              } else {
                SymbolGlyph($r('sys.symbol.circle')).fontSize(24).fontColor([Theme.muted()])
              }
            } else {
              // 文件夹/打开图标（r267：'▣' 在系统字体里缺字形显示为空框，改用官方 Symbol folder_fill）
              Button() {
                SymbolGlyph($r('sys.symbol.folder_fill')).fontSize(18).fontColor([Theme.text()])
              }.border({ width: 1, color: Theme.controlBorder() }).width(40).height(40).borderRadius(20)
                // r823 去每行 glassEffect 模糊（已完成页行内无此钮故顺滑）：
                // 改与类型砖同款实底，观感不变、滚动少一层 blur 合成
                .backgroundColor(Theme.isDark() ? '#262629' : '#E9E9EB')
                .onClick(() => {
                  // r751：文件夹钮定位所在目录（原误打开文件本身）
                  this.openFolderOf(file);
                })
            }
          }
          .padding(12)
          .backgroundColor(Theme.surface())
          .borderRadius(12)
          .onClick(() => {
            this.onCardTap(file);
          })
          .gesture(LongPressGesture({ repeat: false }).onAction(() => {
            if (!this.multiSelect) {
              this.openMenu(file);
            }
          }))
          // r270：记卡片屏幕位置，长按菜单贴卡片下方弹出
          .onAreaChange((oldArea: Area, newArea: Area) => {
            if (!isCurrent) { return; } // r802 Swiper离屏页不覆盖当前页行坐标，防滑动误选整段
            this.fileItemAreas.set(file.path, {
              x: this.areaNum(newArea.globalPosition.x),
              y: this.areaNum(newArea.globalPosition.y),
              w: this.areaNum(newArea.width),
              h: this.areaNum(newArea.height)
            });
          })
        }
        // r346 建、r348 改圆钮：文件行左滑三钮（分享/详细信息/删除，见
        // fileSwipeEndActions）——ListItem 原生 .swipeAction（首页 r268
        // 同款写法），多选时传 {} 不启用
        .swipeAction(this.multiSelect ? {} : { end: { builder: () => { this.fileSwipeEndActions(file); } } })
      }, (file: ListedFile) => file.path + '|' + file.size + '|' + file.mtime + '|' + file.folderLabel + '|' +
        (this.isMatched(file) ? '1' : '0')) // r855 key 不带选中态，防刷选重建重影
    }.width('100%').height('100%').padding({ left: 16, right: 16, bottom: 0 }) // r807 撤 r802 多选留白：留白上渐变罩读成灰层，与首页恒 0 一致
    // r404：多选时列表底部留白 = 壳高 58 + 距底 bottomOffset + 间隙 8——
    // 本页操作条是 Stack 悬浮覆盖（非在流布局），不留白则最后一行滚不到
    // 壳上方；非多选留白 0、原行为不变
    // r445：撤掉多选留白（两模式恒 0，与 HomeTab 同步）——审计定案
    // 同 HomeTab r445 注：留白高过整条栏带、内容到不了栏后方；
    // 撤后内容可滑到胶囊下羽化，与主底栏压列表行为一致
    // r347：同 HomeTab，文件列表也开弹性越界（Spring + alwaysEnabled，
    // 内容不足一屏时也能跟手滑出、松手弹回，照奇妙下载录屏手感）
    .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
    // r410：默认焦点钉在列表上——r405 删掉文件页自有标题行后，搜索
    // TextInput 成了本页第一个可聚焦组件，切到文件页时焦点转移落到
    // 它头上、输入法自动升起（录屏实证）；列表拿默认焦点后不再自动
    // 弹，搜索框点按聚焦行为不变
    .defaultFocus(true)
    // r448：滑动多选改条带分区模型（推翻 r447 的整表手势仲裁，
    // 与 HomeTab 同构）——列表滚动交互两态都恢复原生（不再关
    // enableScrollInteraction、List 本体不再挂 PanGesture），
    // 拖选改由右缘条带独占（见 dragSelStrip）；条带外拖动一律
    // 原生滚动，多选与滚动共存。条带内拖选进行中手指停到列表
    // 上下边缘区时另有边缘自动滚动（见 dragSelAuto* 系列），
    // 其区界基准是 List 本体区段
    .onAreaChange((oldArea: Area, newArea: Area) => {
      if (!isCurrent) { return; }
      this.dragSelListTop = this.areaNum(newArea.globalPosition.y);
      this.dragSelListBottom = this.dragSelListTop + this.areaNum(newArea.height);
    })
    .onTouch((event: TouchEvent) => {
      // r447：新触摸 Down 即清 click 守卫（守卫只拦拖选那一次
      // 触摸收尾的 click，见 dragSelClickGuard 字段注）
      if (event.type === TouchType.Down) {
        this.dragSelClickGuard = '';
      }
    })
    // r451：页签栏滚动隐藏——滚动中把当前 offset 喂跟踪器
    // （判定见 onBarScrollFeed 与 TabBarScrollHideTracker 注）
    .onScrollStart(() => {
      UiActivity.noteScrollStart();
    })
    .onScrollStop(() => {
      UiActivity.noteScrollStop();
    })
    .onDidScroll(() => {
      this.onBarScrollFeed();
    })
      // r448：拖选条带（仅多选态挂载）——右对齐覆盖选择圈列，
      // 条带内点按/拖动归条带，条带外仍是列表原生滚动
      if (this.multiSelect && isCurrent) {
        this.dragSelStrip()
      }
    }.width('100%').height('100%')
    }.width('100%').layoutWeight(1)
    .onRefreshing(() => {
      this.refresh(true).then(() => { // r831 下拉刷新强制真扫（原命中缓存等于没刷）
        this.pulling = false;
      }).catch(() => {
        this.pulling = false;
      });
    })
  }
    }.width('100%').height('100%')
  }

  build() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column() {
        // r427：页签形态（barTopInset>0）的搜索/分段两行已搬进宿主标题
        // 栏 bottomBuilder（MainTabs 的 filesBarBottom，与首页分段同托管
        // 同系统材质——r425/r426 的内容区自绘玻璃带观感与系统材质不同、
        // 真机被否，整带删除），本列只剩列表/加载/空态，顶部以 barTopInset
        // 等高占位让开整个标题栏（栏高已含 bottomBuilder 两行，见
        // barTopInset 字段注）。详细信息页形态（barTopInset=0）根列两行
        // 与旧版逐项一致、无占位
        if (this.barTopInset === 0) {
          this.filesSearchRow(false)
          this.filterPillsRow(false)
        }

        // r823 单列表：只挂当前档一页（原 Swiper 5 页全挂载是滑动卡顿主因）
        Column() {
          this.filePane(this.filter, this.paneScroller(), true);
        }.width('100%').layoutWeight(1).backgroundColor(Theme.background())

      }.width('100%').height('100%')

      // r406：页内操作条（r285–r404 的 HdsActionBar + 玻璃壳）整段删除——
      // 操作条改由 promptAction 自定义弹窗承载（见 onMsMultiSelectChanged
      // 与 MultiSelectBarDialog），列表底部留白（List padding 的多选式）
      // 维持 r404 口径不变。
      // r417：操作条定版回页内直挂（推翻弹窗 / 迷你栏，用户最终拍板）——
      // 根 Stack 底部（alignContent Bottom）居中一条操作条（计数/动作
      // 桥与旧宿主同一套键）；距底 bottomOffset：文件页由 FilesTab 传
      // 页签栏同式 max(bottomInsetVp, 28) + 8，进多选时页签栏由
      // MainTabs 隐藏动画整条收起、操作条正落原页签栏位（r404 形态）；
      // 详细信息页宿主传的值同理（与旧弹窗的偏移语义一致）。外层 Row
      // 整宽 + 内部居中，Stack 横向默认居中与之不冲突；列表底部留白
      // （多选式 58 + bottomOffset + 8）已按此壳位预留，最后一行不被遮。
      // r433：条本体换 HdsTabs 宿主的真系统材质悬浮栏（MultiSelectBarHost，
      // 华为工单 D657224 demo 形态）；距底改经宿主的 bottomMargin 传入
      // （= this.bottomOffset 原值），外层 Row 不再带 padding。
      // r446：挂载条件由 multiSelect 本体改闸门 msHostShown（进多选延
      // 时等页签栏收净、退多选即刻撤，见 onMsMultiSelectChanged）；
      // 入场一次短促升起+淡入（200ms），退场无过渡即刻消失（不对称
      // 转场，保证与页签栏恢复动画零重叠）
      if (this.msHostShown) {
        Row() {
          MultiSelectBarHost({ page: 'files', instanceId: this.msInstanceId,
            bottomMargin: this.bottomOffset })
        }.width('100%').height('100%').justifyContent(FlexAlign.Center)
        // r442：宿主改全屏覆盖（见 MultiSelectBarDialog 头注）——外层
        // Row 同步撑满根 Stack 并设 Transparent，胶囊外区域不阻塞
        // 列表点按 / 滚动与侧滑，命中只落在胶囊本体上
        .hitTestBehavior(HitTestMode.Transparent)
        .transition(TransitionEffect.asymmetric(
          TransitionEffect.OPACITY.combine(TransitionEffect.translate({ y: 16 }))
            .animation({ duration: 250, curve: Curve.EaseOut }),
          TransitionEffect.OPACITY.animation({ duration: 0 })
        ))
      }
    }.width('100%').layoutWeight(1)
    .onVisibleAreaChange([0.5], (visible: boolean) => {
      this.onVisibleChange(visible);
    })
  }
}
