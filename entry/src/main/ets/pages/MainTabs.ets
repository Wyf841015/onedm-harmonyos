/**
 * 主入口（r254 布局改版新增，替代 DownloadList 成为启动页）。
 * r280：底栏改用 HDS 的 HdsTabs（@kit.UIDesignKit）。更正 r279 的一处误判：
 * r279 说“本 SDK 无 UIDesignKit/HdsTabs”是查错了树——当时只搜了 openharmony
 * 侧的 47 个 kit，UIDesignKit 在 hms 侧（sdk/default/hms/ets/kits），HdsTabs
 * 自 6.0.0(20) 起可用（浮动样式/材质参数自 6.1.0(23)），本项目目标 API 26。
 * 改用它的原因：沉浸光感材质和选中高亮的光效滑动本来就是 HdsTabs 的原生渲染
 * （barFloatingStyle.systemMaterialEffect 传材质参数，页签项用 BottomTabBarStyle
 * 原生项），参考应用（奇妙下载）用的也是这一套；r279 在 ArkUI Tabs 上自绘的
 * 滑动胶囊真机不动（见下），不如直接用原生。
 * r279 胶囊不动的根因（代码隔离）：真机上 selectedTab 驱动的图标/文字变色正常
 * （同一个 tabItem builder 在重渲染），而胶囊位置 capsulePos 始终为 0、任何
 * 静止帧都不曾离开首页——说明 capsulePos 从未被写过，断点在
 * Tabs.onChange → animateCapsuleTo → 全局 animateTo 这一段（capsulePos 的
 * 唯一写者）：$$ 双向绑定下页签点按经绑定直接写 selectedTab，挂在其后的
 * onChange→animateTo 链没有在真机上产生 capsulePos 更新。r280 整段删除，
 * 高亮由 HdsTabs 原生渲染，不再有这条链。
 * r281：r280 真机与奇妙下载录屏逐帧对比——材质/切换/状态都正常，但点页签
 * 时没有任何光流过（选中只是图标文字瞬间变色），参考应用每次点选都有一道
 * 蓝光沿浮动栏流向被点页签（约 300ms）。复查 HDS 声明找到两个相关开关：
 * ① HdsTabsFloatingStyle.lightColor（@since 6.1.0(23)，文档仅一句
 * “Sets light color”）——整个 hms 声明树里唯一带 light 语义的字段，
 * r280 没设；② animationDuration 文档是“tab switching animation”的时长，
 * r280 设 0，若光效属于切换动画则被一并压掉。本版两处一起开：lightColor
 * 设选中蓝 #007AFF（与参考录屏的光色一致），animationDuration 0→300
 * （与参考光效时长一致；代价是页面内容切换也带 300ms 动画，不再是瞬间
 * 切换）。其余候选已排除：HdsAnimationMode 只被 Controller 的
 * applyHideAnimation/applyShowAnimation（整栏隐藏/显示）消费，与选中无关；
 * HdsBarStyle 是 mini 栏收起/展开枚举、HdsTabsBarChangeMode 是其回调模式
 * 标签，本栏不用 miniBar。属假设，待真机验证。
 * r410：推翻 r281「本栏不用 miniBar」——多选操作条的沉浸光感材质三轮弹窗
 * 通道（r406/r407/r409）真机均不显，而 SystemMaterialParams 在整个 HMS SDK
 * 里只有标题栏与 HdsTabs 悬浮栏两个宿主，故把操作条搬进悬浮栏的 miniBar
 * （HdsTabsMiniBar，@since 6.1.0(23)）：miniBarBuilder 放现成的
 * MultiSelectBarContent（ComponentContent 承载，计数/动作桥与弹窗版同一套），
 * enableMiniBarBackground 跟随页签栏（即底栏同款材质），进/出多选由
 * syncTabBarVisibility 改道 applyMiniBarStyle(EXPAND/COLLAPSE) 驱动，
 * 不再整栏隐藏。实验性质，待真机验证。
 * r411：r410 真机结论——材质成了（迷你栏背景跟随页签栏），但只要 style
 * 里配了 miniBar，收起态也常驻一个可见的小圆药丸（该组件本是常驻辅助
 * 药丸的设计），页签栏被挤窄、药丸里计数还被裁。故改按需装配：miniBar
 * 字段只在多选期间出现在 tabsFloatingStyle 里（msBarMiniActive 开关），
 * 进多选先装配、延迟一拍再 EXPAND，退多选先 COLLAPSE、等动画完再卸下
 * 字段；迷你栏宽度设满 306（内容本体尺寸），展开后不裁计数与三钮。
 * 另按奇妙下载录屏的形态（同一条栏原地变形、无并排第二条栏），进多选
 * 同时 applyHideAnimation 隐藏页签栏本体、退多选 applyShowAnimation
 * 恢复；hide 是否会连迷你栏一起隐藏是本包头号待验问题。
 * r412：上述 hide/show 配合已被真机否决并删除——r411 进多选底部全空，
 * applyHideAnimation 把整个悬浮栏组件（本体 + 迷你栏）一起隐藏，展开的
 * 迷你栏也被吞；hide 与 miniBar 不能共存，定案。本版只保留迷你栏的
 * EXPAND/COLLAPSE 与按需装配，页签栏本体在多选期间不再隐藏。
 * r417：用户最终拍板推翻迷你栏路线（真机日志实证迷你栏与页签栏是
 * 56↔253.7 此消彼长的双段式，变不成奇妙那种单条胶囊）——多选操作条
 * 改回 r404 形态：页签栏用 HDS 隐藏动画整条收起（syncTabBarVisibility
 * 恢复 hide/show 驱动），操作条回到页内自绘磨砂玻璃胶囊（HomeTab /
 * FileListView 根 Stack 底部直挂 MultiSelectBarContent）。miniBar 字段、
 * msBarPage 发布、ComponentContent 承载整套删除。
 * 四个页签内容靠 HdsTabs 默认缓存（不设 cachedMaxCount = 全部缓存不释放），
 * 状态（滚动位置、已选内容、浏览器状态）切页签不丢失，首页启动自动续传只跑一次。
 * 底部补偿不收回：浮动栏是盖在内容区之上的（barOverlap），不是占位栏——
 * 设置页 bottomPadding 132（r787 加大防底部日志/关于被栏遮，其上还叠 navBarHeightVp）、首页/文件页的 104 保持不动，
 * 与 r279 的几何审计一致（栏边距：左右 24、底部 max(底部避让,28)+8）。
 */
import common from '@ohos.app.ability.common';
import { SymbolGlyphModifier, SegmentButton, SegmentButtonOptions, Chip, uiMaterial } from '@kit.ArkUI';
import { LengthMetrics } from '@ohos.arkui.node';
import { HdsNavigation, HdsNavDestination, ScrollEffectType, BlurStrategy } from '@kit.UIDesignKit'; // r820 主底栏改 ArkUI Tabs 真材质宿主（同浏览器底栏）
import { logInfo, logWarn, redactUrlForLog } from '../utils/Logger';
import { UiActivity } from '../utils/UiActivity'; // r866 预载避让滑动
import { FileLister, FileKind, ListedFile } from '../utils/FileLister';
import { ThumbnailService, ThumbKind, ThumbPrewarmItem } from '../services/ThumbnailService';
import EntryAbility from '../entryability/EntryAbility';
import { Theme } from '../services/Theme';
import { TabScrollers, FILES_BAR_BOTTOM_HEIGHT, HOME_BAR_BOTTOM_HEIGHT } from '../services/TabScrollers';
import { PageScrollers } from '../services/PageScrollers';
import { Immersive } from '../services/Immersive';
import { NavStore } from '../services/NavStore';
import { WebViewFetcher } from '../services/WebViewFetcher';
import { HomeTab } from '../components/HomeTab';
import { SniffHostWeb } from '../components/SniffHostWeb';
import { SniffHost } from '../services/SniffHost';
import { CdpPassiveSniffer } from '../services/CdpPassiveSniffer';
import { FilesTab } from '../components/FilesTab';
import { BrowseTab } from '../components/BrowseTab';
import { Settings } from '../pages/Settings';
import { About } from '../pages/About';
import { Logs } from '../pages/Logs';
import { Licenses } from '../pages/Licenses';
import { Shortcuts } from '../pages/Shortcuts';
import { ThemePreview } from '../pages/ThemePreview';
import { Aria2Settings } from '../pages/Aria2Settings';
import { TaskDetails } from '../pages/TaskDetails';
import { History } from '../pages/History';
import { FileDetails } from '../pages/FileDetails';
import { BrowserLite } from '../pages/BrowserLite';
import { Bookmarks } from '../pages/Bookmarks';
import { CapturedLinks } from '../pages/CapturedLinks';
import { DriveBrowser } from '../pages/DriveBrowser';
import { ManualFilters } from '../pages/ManualFilters';
import { Passwords } from '../pages/Passwords';
import { SchedulerPage } from '../pages/SchedulerPage';
import { SiteSettingsList } from '../pages/SiteSettingsList';
import { UrlAppMappingPage } from '../pages/UrlAppMapping';
import { TextViewer } from '../pages/TextViewer';
import { VideoPlayer } from '../pages/VideoPlayer';
import { ImageViewer } from '../pages/ImageViewer';
import { AudioPlayer } from '../pages/AudioPlayer';
import { FolderView } from '../pages/FolderView';

@Entry
@Component
struct MainTabs {
  /** 底部避让高度（vp）：EntryAbility 启动时写入，avoidAreaChange 监听更新 */
  @StorageProp('bottomInsetVp') bottomInsetVp: number = 20;
  /** r892：回前台信号——后台停掉的宿主闲置巡检靠它重启 */
  @StorageProp('appForegroundTick') @Watch('onAppForegroundTick') appForegroundTick: number = 0;
  @StorageProp('topInsetVp') topInsetVp: number = 48; // r825 分段/搜索浮层定位（标题带 56 之下）
  @State homeSegmentToggleOn: boolean = false; // r825 Toggle 真材质宿主选中态复位用
  @State filesSegmentToggleOn: boolean = false;
  @State homeSearchToggleOn: boolean = false;
  @State filesSearchToggleOn: boolean = false;
  @State homeSearchClearToggleOn: boolean = false;
  @State backToggleOn: boolean = false; // r888 二级页返回钮 Toggle 真材质宿主复位用
  @State filesSearchClearToggleOn: boolean = false;
  @State selectedTab: number = 0;
  @State visitedTabs: boolean[] = [true, false, false, false];
  @State hostMounted: boolean = false;
  private tabBuildTimers: number[] = [-1, -1, -1, -1];
  private hostMountTimer: number = -1;
  private filePreloadTimer: number = -1;
  private filePreloadDone: boolean = false;
  private tabPreloadTimer: number = -1; // r868 可让步串行预载队列
  private tabPreloadQueue: number[] = [];
  private hostIdleTimer: number = -1; // r868 旁听宿主闲置挂起巡检
  private hostIdleStreak: number = 0;
  /** r364：首页标题栏桥的渲染侧订阅（状态本体归 HomeTab，本页只读渲染；
   * 'homeMultiSelect' 与 onBackPress 读的同一键。计数两键带 Watch 改分段字，
   * 分段下标键带 Watch 对齐选中态——守卫见各 Watch 方法） */
  @StorageProp('homeMultiSelect') @Watch('onHomeMultiSelectChanged') barMultiSelect: boolean = false;
  /** r404：文件页多选镜像（FilesTab 同步写入 'filesMultiSelect'，与 onBackPress
   * 读的同一键）——与 barMultiSelect 一起驱动页签栏显隐（见 syncTabBarVisibility） */
  @StorageProp('filesMultiSelect') @Watch('onFilesMultiSelectChanged') barFilesMultiSelect: boolean = false;
  /** r451：页签栏滚动隐藏桥（状态本体归各页签的 TabBarScrollHideTracker，
   * 写 AppStorage 'tabBarScrollHidden' 本体）——与多选判据一起驱动页签栏
   * 显隐（见 syncTabBarVisibility）：滑到底部才隐藏、离开底部恢复 */
  @StorageProp('tabBarScrollHidden') @Watch('onTabBarScrollHiddenChanged') barScrollHidden: boolean = false;
  /** r417：页签栏隐藏状态已施加到的值（syncTabBarVisibility 的幂等守卫，
   * 状态未变不重复调 hide/show 动画）。r404–r409 本字段守的即此隐藏动画，
   * r410–r416 迷你栏期改守 applyMiniBarStyle，r417 随路线回退恢复原职 */
  private tabBarHiddenApplied: boolean = false;
  @State tabBarHidden: boolean = false; // r820 ArkUI 底栏隐藏态（translate+opacity 动画）
  @StorageProp('homeSelectedCount') barSelectedCount: number = 0;
  @StorageProp('homeAllSelected') barAllSelected: boolean = false;
  @StorageProp('homeVisibleCount') barVisibleCount: number = 0;
  /** r405：文件页标题栏桥的渲染侧订阅（状态本体归 FilesTab，本页只读渲染）：
   * 已选计数与全选标记，供 filesBarTitleRow 渲染「已选 N 个」与全选钮文案 */
  @StorageProp('filesSelectedCount') barFilesSelectedCount: number = 0;
  @StorageProp('filesAllSelected') barFilesAllSelected: boolean = false;
  /** r427：文件页标题栏 bottomBuilder 两行（搜索 + 筛选分段）的渲染侧
   * 订阅——状态本体归 FileListView（页签形态）：关键词与点按激活标记只读
   * 渲染、写回走 AppStorage 本体；筛选键带 Watch 对齐分段选中态、四计数
   * 带 Watch 原地改分段文案（与首页段的 homeBarSegmentIndex / 计数改字
   * 同构，见 onFilesBarFilterKindChanged / onFilesBarCountsChanged） */
  @StorageProp('filesKeyword') barFilesKeyword: string = '';
  @StorageProp('filesSearchArmed') barFilesSearchArmed: boolean = false;
  @StorageProp('filesFilterKind') @Watch('onFilesBarFilterKindChanged') barFilesFilterKind: string = 'all';
  @StorageProp('filesCountAll') @Watch('onFilesBarCountsChanged') barFilesCountAll: number = 0;
  @StorageProp('filesCountVideo') @Watch('onFilesBarCountsChanged') barFilesCountVideo: number = 0;
  @StorageProp('filesCountPhoto') @Watch('onFilesBarCountsChanged') barFilesCountPhoto: number = 0;
  @StorageProp('filesCountAudio') @Watch('onFilesBarCountsChanged') barFilesCountAudio: number = 0;
  @StorageProp('filesCountOther') @Watch('onFilesBarCountsChanged') barFilesCountOther: number = 0;
  /** r430：首页标题栏 bottomBuilder 搜索行（homeBarSearchRow）的渲染侧
   * 订阅——状态本体归 HomeTab（searchKeyword），栏侧只读渲染、写回走
   * AppStorage 本体（'homeKeyword' 输入/清空、'homeSearchArmed' 点按
   * 激活），与文件页 barFilesKeyword / barFilesSearchArmed 同构 */
  @StorageProp('homeKeyword') barHomeKeyword: string = '';
  @StorageProp('homeSearchArmed') barHomeSearchArmed: boolean = false;
  @State filesSegmentIndexes: number[] = [0];
  /** r427：文件筛选分段的选项对象（与 FileListView 页内版逐项同源：
   * capsule、字号 14、buttonPadding 8、ULTRA_THIN 材质；选中配色按用户
   * 定版黑底白字 #000000 / #FFFFFF——与首页段的 sys 资源钉法不同，这里
   * 是显式色对、深浅两态同值，无需主题同步改色）。计数文案由
   * onFilesBarCountsChanged 原地改字（@Observed，与首页段同法） */
  /** r800 回退原生 SegmentButton（用户定：按钮操作逻辑改回之前那样）：
   * 文件分段选项（capsule、字号14、黑底白字选中、ULTRA_THIN材质），
   * 5档含其他；计数由 onFilesBarCountsChanged 原地改字 */
  @State filesSegmentOptions: SegmentButtonOptions = SegmentButtonOptions.capsule({
    buttons: [{ text: '全部(0)' }, { text: '视频(0)' }, { text: '照片(0)' },
      { text: '音频(0)' }, { text: '其他(0)' }],
    fontSize: 14,
    selectedFontSize: 14,
    selectedBackgroundColor: '#000000', // r826 恢复纯黑选中块（用户定：文件段要黑）
    selectedFontColor: '#FFFFFF',
    buttonPadding: { top: 8, bottom: 8, left: 8, right: 8 },
    backgroundColor: Color.Transparent // r825 轨道透明，材质由外层 Toggle 宿主（同底栏 barMaterial）承担
  });
  /** r425：设置页签子菜单的 @StorageProp 镜像已整套删除——本栏标题与
   * 返回箭头都撤掉后（见 settingsBarTitleRow 注）再无渲染侧消费者；子
   * 菜单的返回消费在 handleRootBack 里直读 AppStorage 本体，不经镜像 */
  /** r486：设置页签标题行恢复渲染侧消费者——只读订阅 'settingsSubMenu'
   *（状态本体归 Settings 的 @StorageLink），供 settingsBarTitleRow 区分
   * 根层（显「设置」）与页内子菜单（空置、保持 r425 定版）；返回消费仍
   * 走 handleRootBack 直读本体，不经本镜像 */
  @StorageProp('settingsSubMenu') @Watch('onTabBarScrollHiddenChanged') barSettingsSubMenu: string = ''; // r862 子菜单藏底栏
  @StorageProp('homeDlCount') @Watch('onHomeBarCountsChanged') barDlCount: number = 0;
  @StorageProp('homeCompCount') @Watch('onHomeBarCountsChanged') barCompCount: number = 0;
  @StorageProp('homeBarSegmentIndex') @Watch('onHomeBarSegmentIndexChanged') barSegmentIndex: number = 0;
  /** r396：浏览器派发下载后跳首页的信号水位（BrowserLite 自增
   * 'goHomeDownloadsSignal'）。r394/r395 用 @StorageProp+@Watch 在本页
   * 消费，真机实证不可靠：信号在 Home 目标页被浏览器压栈页盖住时写入，
   * @Watch 被吸收、处理方法不跑，弹页后只露出浏览页签起始页。改在 Home
   * 目标页 onShown 里直读 AppStorage 消费（见 destinationBuilder 的 Home
   * 分支），本字段只留水位守卫，同值不重复执行 */
  private lastGoHomeSignal: number = 0;
  /** r468：'goHomeDownloadsSignal' 的 @StorageProp 镜像——补栈底场景的
   * 消费：浏览页签本体点 ↓ 回首页时 Home 目标页不会重新 onShown，
   * onShown 直读走不到；栈底未被盖住时 @Watch 可靠，触发后与 onShown
   * 共用 consumeGoHomeSignal、按 lastGoHomeSignal 水位去重，只消费
   * 一次。压栈场景仍以 onShown 直读为准（@Watch 被盖住时可能被吸收，
   * 两路互补） */
  @StorageProp('goHomeDownloadsSignal') @Watch('onGoHomeSignalChanged') goHomeSignalMirror: number = 0;
  /** r396：页签控制器——程序切页签（跳首页 / 回浏览器）除落 selectedTab
   * 外再调 changeIndex 双保险（宿主原设计只有点按一条切换来源、HdsTabs
   * 只给单向 index；r395 真机上 selectedTab 已落 0 而页签没切过去） */
  private tabsController: TabsController = new TabsController(); // r820 ArkUI Tabs 控制器（同浏览器底栏宿主）
  /** r394（追加）：一次性“返回回浏览器”武装——跳首页落定后，用户在首页
   * 按返回 → 回浏览页签而不是退出应用（消费在 handleRootBack）。作废条件：
   * 用户手动切页签（onChange 判别）、Home 被压栈页盖住（Home 目标页
   * onHidden）、首页进入多选（barMultiSelect 的 Watch），任一发生即按
   * 平常返回行为，不再跳 */
  private returnToBrowserArmed: boolean = false;
  /** r394（追加）：信号驱动切页签的目标下标——onChange 拿它区分程序切换
   * 与用户点按（回调下标与它同值 = 程序切换，不作废武装）；-1 = 无待判
   * 的程序切换 */
  private lastSignalTabTarget: number = -1;
  @State homeSegmentIndexes: number[] = [0];
  /** r809 分段拖动松手切档：原生 SegmentButton 只有点按回调，拖动跟手
   * 只是材质光效、松手不切档。外层并行横向 Pan 记录落点，松手按落点
   * 所在档调用与点按相同切页逻辑；区域由 onAreaChange 实测。 */
  private homeSegGlobalX: number = 0;
  private homeSegWidth: number = 0;
  private filesSegGlobalX: number = 0;
  private filesSegWidth: number = 0;
  private segDragSuppressUntil: number = 0;
  private segDragSuppressIndex: number = -1;
  private segDragSuppressHome: boolean = true;
  /** r364：标题栏分段的选项对象（V1 capsule，r362 形态——@Observed 选项 +
   * 原地改字是与 AppStorage 桥最简的接法，故不沿用 r363 的 V2）。材质细化
   * （聚合技能组件参考的 FloatingControl 令牌）：传 ULTRA_THIN 实例
   * （Theme.immersive 构造自带 interactive + applyShadow），不走设置映射的
   * 默认厚度；选中胶囊配色沿用本应用 r362 钉法（浅底 + 深字），不抄其
   * 透明选中底 + 手绘下划线（那是对方的视觉设计、非本应用形态） */
  @State homeSegmentOptions: SegmentButtonOptions = SegmentButtonOptions.capsule({
    buttons: [{ text: '下载中(0)' }, { text: '已完成(0)' }],
    fontSize: 14,
    selectedFontSize: 14,
    selectedBackgroundColor: $r('sys.color.segment_button_checked_foreground_color'), // r826 恢复系统选中色，选中块明显
    selectedFontColor: $r('sys.color.ohos_id_color_text_primary'),
    buttonPadding: { top: 8, bottom: 8, left: 8, right: 8 },
    backgroundColor: Color.Transparent // r825 轨道透明，材质由外层 Toggle 宿主（同底栏 barMaterial）承担
  });
  /** r369：主题重画计数（BrowserLite 同款式）：切主题时 themeListener 自增，
   * 本页 build / destinationBuilder 里的 Theme.background() 绑定随之重算——
   * Home 目标页底色（Home 分支的 backgroundColor）靠它在明暗切换时即时跟色 */
  @State themeTick: number = 0;
  private themeListener: () => void = () => {
    this.themeTick++;
    this.syncHomeSegmentColors();
    // r825：分段材质在 Toggle 宿主上随 build 取 Theme.barMaterial()，选项对象不再钉材质实例
  };

  /** r800 恢复 r371：首页分段选中配色随主题成对同步（深色深灰胶囊白字，
   * 防白底白字；浅色原 sys 资源） */
  private syncHomeSegmentColors(): void {
    if (Theme.isDark()) {
      this.homeSegmentOptions.selectedBackgroundColor = '#3A3A3C'; // r826 深色实底选中块
      this.homeSegmentOptions.selectedFontColor = '#FFFFFF';
    } else {
      this.homeSegmentOptions.selectedBackgroundColor =
        $r('sys.color.segment_button_checked_foreground_color');
      this.homeSegmentOptions.selectedFontColor = $r('sys.color.ohos_id_color_text_primary');
    }
  }

  onPageShow(): void {
    this.syncHomeSegmentColors(); // r826 深色冷启也用实底选中块
    // r364：标题栏分段与 HomeTab 发布值的初始对齐（HomeTab 若在本页 Watch
    // 就绪前已发布，@StorageProp 初值已含其值、但改字/对齐靠 Watch 触发；
    // 此处主动同步一次兜底，两方法自带同值守卫、重复调用无副作用）
    this.onHomeBarCountsChanged();
    this.onHomeBarSegmentIndexChanged();
    // r427：文件分段的计数改字 / 选中对齐同理兜底同步一次（两方法自带
    // 同值守卫，重复调用无副作用）
    this.onFilesBarCountsChanged();
    this.onFilesBarFilterKindChanged();
    // 回到主入口，同步一次状态栏图标反色（按系统主题反色）
    Immersive.syncStatusBarIconColor(getContext(this) as common.UIAbilityContext);
    // idmtheme 主题链接：从其他应用点主题链接进来时跳去主题预览
    const themeUrl: string = EntryAbility.pendingThemeUrl;
    if (themeUrl.length > 0) {
      EntryAbility.pendingThemeUrl = '';
      NavStore.push('ThemePreview', { themeUrl: themeUrl });
    }
  }

  /** r868 P0 点击抢占：点按页签立即挂载（删原 320ms 延迟空白），
   * 并从预载队列摘除该页，队列继续服务其余页。浏览页签本体是无 Web
   * 的壳（搜索框+历史/收藏，Web 只在点搜索进 BrowserLite 时建），
   * 挂载即有内容，骨架与 Web 解耦。 */
  private markTabVisited(index: number): void {
    if (index < 0 || index >= this.visitedTabs.length) {
      return;
    }
    this.tabPreloadQueue = this.tabPreloadQueue.filter((t: number) => t !== index);
    if (this.visitedTabs[index]) {
      return;
    }
    const next: boolean[] = this.visitedTabs.slice();
    next[index] = true;
    this.visitedTabs = next;
  }

  private requestBarSearchFocus(tabIndex: number, armedKey: string, inputId: string): void {
    const canRequestFocus = (): boolean => this.selectedTab === tabIndex &&
      (AppStorage.get<boolean>(armedKey) ?? false);
    setTimeout(() => {
      if (canRequestFocus()) {
        focusControl.requestFocus(inputId);
      }
    }, 50);
    setTimeout(() => {
      if (canRequestFocus()) {
        focusControl.requestFocus(inputId);
      }
    }, 150);
  }

  private preloadFilesAndThumbs(): void {
    if (this.filePreloadDone) {
      return;
    }
    this.filePreloadDone = true;
    try {
      const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
      ThumbnailService.init(ctx.filesDir);
      FileLister.listDownloadDir(ctx).then((files: ListedFile[]) => {
        logInfo(`[文件预扫] 完成 files=${files.length}`);
        const items: ThumbPrewarmItem[] = [];
        for (const f of files) {
          if (items.length >= 24) {
            break;
          }
          if (f.kind === FileKind.VIDEO || f.kind === FileKind.PHOTO) {
            const item: ThumbPrewarmItem = new ThumbPrewarmItem();
            item.path = f.path;
            item.size = f.size;
            item.mtime = f.mtime;
            item.kind = f.kind === FileKind.VIDEO ? ThumbKind.VIDEO : ThumbKind.PHOTO;
            items.push(item);
          }
        }
        setTimeout(() => {
          ThumbnailService.prewarm(items);
        }, 4000);
        if (!this.visitedTabs[1]) {
          const next: boolean[] = this.visitedTabs.slice();
          next[1] = true;
          this.visitedTabs = next;
        }
      }).catch(() => {
        // 预扫失败不影响首帧与文件页签自身加载
      });
    } catch (e) {
      // 预扫失败不影响首帧
    }
  }


  /** r868 可让步串行预载队列：首帧后静默 500ms，设置→文件→浏览壳
   * 依次预挂载（visited 置真、Hidden 常驻），每步间隔 150ms；
   * 滑动/交互中延后 250ms 让路（最多 20 次后照常，防无限推迟）；
   * 点击抢占见 markTabVisited。文件页挂载先出快照，目录预扫仍 3 秒。 */
  private runTabPreloadQueue(deferCount: number): void {
    if (this.tabPreloadTimer >= 0) {
      return;
    }
    this.tabPreloadTimer = setTimeout(() => {
      this.tabPreloadTimer = -1;
      while (this.tabPreloadQueue.length > 0 &&
        this.visitedTabs[this.tabPreloadQueue[0]]) {
        this.tabPreloadQueue.shift();
      }
      if (this.tabPreloadQueue.length === 0) {
        return;
      }
      if (deferCount < 20 && UiActivity.isInteracting()) {
        this.runTabPreloadQueue(deferCount + 1);
        return;
      }
      const tabIndex: number = this.tabPreloadQueue.shift() ?? -1;
      if (tabIndex >= 0 && !this.visitedTabs[tabIndex]) {
        const next: boolean[] = this.visitedTabs.slice();
        next[tabIndex] = true;
        this.visitedTabs = next;
        logInfo(`[启动耗时] 页签预载完成 tab=${tabIndex}`);
      }
      if (this.tabPreloadQueue.length > 0) {
        this.tabPreloadTimer = setTimeout(() => {
          this.tabPreloadTimer = -1;
          this.runTabPreloadQueue(0);
        }, 150);
      }
    }, deferCount > 0 ? 250 : 500);
  }

  /** r868 Hidden 不等于冻结：旁听宿主无会话无等待者连续闲置约 60 秒
   * （30 秒巡检两次）即置空挂起，停页面定时器/媒体；下轮旁听照常载入。 */
  private onAppForegroundTick(): void {
    this.armHostIdleWatch();
  }

  private armHostIdleWatch(): void {
    if (this.hostIdleTimer >= 0 || !UiActivity.isForeground()) {
      return;
    }
    // r892：后台整表停巡检（切后台已释放闲置宿主），回前台经
    // appForegroundTick 重启；此前后台每 5 分钟仍唤醒一次
    this.hostIdleTimer = setTimeout(() => {
      this.hostIdleTimer = -1;
      if (!UiActivity.isForeground()) {
        this.hostIdleStreak = 0;
        return;
      }
      if (SniffHost.isIdleCandidate() &&
        !CdpPassiveSniffer.hasActiveSession()) {
        this.hostIdleStreak++;
        if (this.hostIdleStreak >= 2) {
          this.hostIdleStreak = 0;
          SniffHost.blank('idle60s');
        }
      } else {
        this.hostIdleStreak = 0;
      }
      this.armHostIdleWatch();
    }, 30000);
  }

  aboutToAppear(): void {
    // r366 兜底：NavStore 初始栈在类加载时已带 'Home' 初始路径，栈为空只可能是
    // 初始路径被意外清掉——补推一次，保证四页签宿主目标页恒在栈底
    if (NavStore.stack.size() === 0) {
      NavStore.stack.pushPath({ name: 'Home' }, false);
    }
    // r369：主题监听（HomeTab / BrowserLite 同款注册式），切主题时 bump
    // themeTick 让本页的 Theme.background() 绑定重算
    Theme.onThemeChanged(this.themeListener);
    logInfo(`[启动耗时] MainTabs aboutToAppear t=${Date.now()}`);
    // 旁听宿主/文件预扫延后：首帧后 1.2s 挂宿主、3s 再扫下载目录+
    // 缩略图预热，避免与首帧渲染和后台 store 初始化抢主线程。
    // （此前定时器误放在 themeListener 里，靠主题通知触发。）
    if (!this.hostMounted && this.hostMountTimer < 0) {
      this.hostMountTimer = setTimeout(() => {
        this.hostMountTimer = -1;
        this.hostMounted = true;
        logInfo(`[启动耗时] 旁听宿主延后挂载 t=${Date.now()}`);
      }, 1200);
    }
    if (!this.filePreloadDone && this.filePreloadTimer < 0) {
      this.filePreloadTimer = setTimeout(() => {
        this.filePreloadTimer = -1;
        this.preloadFilesAndThumbs();
      }, 3000);
    }
    // r868 预载队列（r867 的 300/600ms 基线升级为可让步串行队列）：
    // 静默500ms后设置→文件→浏览壳依次挂载，约800ms内四页齐备。
    this.tabPreloadQueue = [3, 1, 2];
    this.runTabPreloadQueue(0);
    this.armHostIdleWatch();
    // r371：首帧前先把分段选中配色按当前主题对齐一次（字段初值是浅色钉法，
    // 深色启动时靠这一下在挂载前纠正，之后靠 themeListener 跟随）
  }

  aboutToDisappear(): void {
    Theme.offThemeChanged(this.themeListener);
    if (this.hostMountTimer >= 0) {
      clearTimeout(this.hostMountTimer);
      this.hostMountTimer = -1;
    }
    if (this.filePreloadTimer >= 0) {
      clearTimeout(this.filePreloadTimer);
      this.filePreloadTimer = -1;
    }
    if (this.tabPreloadTimer >= 0) {
      clearTimeout(this.tabPreloadTimer);
      this.tabPreloadTimer = -1;
    }
    if (this.hostIdleTimer >= 0) {
      clearTimeout(this.hostIdleTimer);
      this.hostIdleTimer = -1;
    }
    for (let i: number = 0; i < this.tabBuildTimers.length; i++) {
      if (this.tabBuildTimers[i] >= 0) {
        clearTimeout(this.tabBuildTimers[i]);
        this.tabBuildTimers[i] = -1;
      }
    }
  }

  onBackPress(): boolean {
    // r366：页签层的返回消费逻辑抽到 handleRootBack，与 Home 目标页的
    // onBackPressed 共用同一份（目标页在栈顶时返回事件先到目标页回调，
    // 本页级回调只在栈底目标页未消费、事件继续冒泡时兜底，逻辑重复执行无副作用）
    if (this.handleRootBack()) {
      return true;
    }
    // r373：栈底无可消费时不能放行系统默认——框架会把栈底的 Home 目标页
    // 也弹栈，栈空后只剩根占位空白页（详见 moveToBackgroundAtRoot）。栈上还有压栈
    // 目标页时（size>1）仍放行默认弹页，目标页自己的返回不受影响。
    if (NavStore.stack.size() <= 1) {
      return this.moveToBackgroundAtRoot();
    }
    return false;
  }

  /** r373/r900：栈底顶层返回的收尾——回桌面（Ability 移到后台）并消费手势。
   * 根因：r366 把四页签宿主改成栈底目标页 'Home' 后，顶层返回走到
   * handleRootBack 无可消费、返回 false，HdsNavigation 的默认处理是把栈顶
   * 目标页弹栈——Home 是栈底也被弹掉，栈变空只剩根占位空白页（r372 真机
   * 实证），故栈底返回必须自己接管、不能放行默认弹栈。
   * r373 当时用 terminateSelf 结束 Ability 复刻“返回退出”；r900 用户定
   * 主页面侧滑应回桌面而不是退出软件，改官方 UIAbilityContext.
   * moveAbilityToBackground()（API 12+，Promise）：进程与页面状态保留、
   * 下载/托管照常，切回前台走 onForeground 对账（r898/r899）。失败也返回
   * true：宁可留在当前页，也不放行弹栈进空白页。显式“退出”入口
   * （HomeTab.exitApp 停下载退出）不受影响，仍 terminateSelf。 */
  private moveToBackgroundAtRoot(): boolean {
    try {
      const context: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
      context.moveAbilityToBackground().then(() => {
        logInfo('[r900] 主页面侧滑回桌面（moveAbilityToBackground）');
      }).catch((err: Error) => {
        logWarn(`[r900] 回桌面失败: ${err.message}`);
      });
    } catch (e) {
      logWarn(`[r900] 回桌面失败: ${(e as Error).message}`);
    }
    return true;
  }

  /** r468：@Watch 消费入口——栈底（未被压栈页盖住）时信号变化走这里，
   * 与 Home 目标页 onShown 共用同一消费函数（见 consumeGoHomeSignal） */
  private onGoHomeSignalChanged(): void {
    this.consumeGoHomeSignal();
  }

  /** r469：作废“回浏览器”武装的统一出口——连 ↓ 交接的页面/滚动位置
   * 一并清掉，防下一次武装（未必带交接）时误用陈值。各作废点（手动切
   * 页签 / Home 被压栈页盖住 / 首页进多选）都走这里，不再直接写字段 */
  private disarmReturnToBrowser(): void {
    this.returnToBrowserArmed = false;
    AppStorage.setOrCreate<string>('returnBrowserUrl', '');
    AppStorage.setOrCreate<number>('returnBrowserScrollY', 0);
    // r471：↓ 交接的网页内历史链一并清（防下一次未带链的武装误用陈链）
    AppStorage.setOrCreate<string>('returnBrowserChain', '');
  }

  /** 跳首页信号的消费（r396 的 Home 目标页 onShown 直读与 r468 的 @Watch
   * 共用）：水位未变整段跳过；变了则武装一次性“返回回浏览器”、自增
   * 'multiSelectExitSignal'（切页签退出多选，r343）、记程序切换目标、
   * 落 selectedTab 并经控制器 changeIndex(0) 双路切页签。随后 onChange
   * 的同值回调据目标判为程序切换，不作废武装、不重复发信号 */
  private consumeGoHomeSignal(): void {
    const sig: number = AppStorage.get<number>('goHomeDownloadsSignal') ?? 0;
    if (sig !== this.lastGoHomeSignal) {
      this.lastGoHomeSignal = sig;
      this.returnToBrowserArmed = true;
      const n: number = AppStorage.get<number>('multiSelectExitSignal') ?? 0;
      AppStorage.setOrCreate<number>('multiSelectExitSignal', n + 1);
      this.lastSignalTabTarget = 0;
      this.markTabVisited(0);
      this.selectedTab = 0;
      this.tabsController.changeIndex(0);
      logInfo(`GoHome onShown consume sig=${sig}`);
    }
  }

  /** 页签层返回消费（r291 规则）：多选开着先退多选、设置子菜单开着先回主菜单 */
  private handleRootBack(): boolean {
    // r291：首页/文件页签多选开着时，返回手势先退出多选（操作条 ✕ 已删），
    // 与设置子菜单同一套 AppStorage 机制：本处只发信号并消费手势，退出动作由页签页执行
    if (this.selectedTab === 0) {
      const ms: boolean = AppStorage.get<boolean>('homeMultiSelect') ?? false;
      if (ms) {
        const n: number = AppStorage.get<number>('homeMultiExit') ?? 0;
        AppStorage.setOrCreate<number>('homeMultiExit', n + 1);
        return true;
      }
      // r394（追加）：一次性“返回回浏览器”——跳首页后用户在首页按返回，
      // 回浏览页签而不是退出应用（武装/作废见 returnToBrowserArmed 字段
      // 注）。栈深显式查 <=1：本方法也被页级 onBackPress 在事件冒泡时
      // 调用，那时可能有压栈页在顶，不该隔着它切页签。本分支在
      // selectedTab===0 的守卫内，且武装的唯一入口 consumeGoHomeSignal
      // 落定动作就是切到首页页签——消费时当前页签必为首页，无例外路径。
      // r470：有 ↓ 交接页面时不再切页签。r469 改压栈恢复后，r394 的先
      // 切浏览页签成了恢复页的垫底：pop 掉恢复页露出的不是首页、而是
      // 浏览起始页（用户实测）。改为保持首页页签、直接把恢复页压在
      // Home 目标页之上，再按返回 pop 即回首页，与 ↓ 构成一对往返。
      // 切页签配套的记账随之撤除：lastSignalTabTarget 只供 onChange
      // 判别程序/手动切换，不切就没有待判的切换（留着会把下一次手动
      // 点浏览页签误判为程序切换）；multiSelectExitSignal 是 r343 的
      // 切页签退出多选信号，不切页签无从谈起（首页多选在本分支上方
      // 已先行处理，文件多选在切到首页那一刻已由 onChange 退掉）。
      // 无交接（无痕/空白页 ↓ 不写交接）时没有页面可压栈，维持 r468
      // 的切浏览页签兜底及其全套记账，逐字不变。
      if (this.returnToBrowserArmed && NavStore.stack.size() <= 1) {
        this.returnToBrowserArmed = false;
        // r469：↓ 交接的页面还在就按它重开浏览器——直接回到离开时那一页
        // （带滚动位置）。读后即清、只生效一次
        const backUrl: string = AppStorage.get<string>('returnBrowserUrl') ?? '';
        const backScrollY: number = AppStorage.get<number>('returnBrowserScrollY') ?? 0;
        // r471：网页内历史链一并读走（恢复实例靠它逐级回退），同样读后即清
        const backChain: string = AppStorage.get<string>('returnBrowserChain') ?? '';
        AppStorage.setOrCreate<string>('returnBrowserUrl', '');
        AppStorage.setOrCreate<number>('returnBrowserScrollY', 0);
        AppStorage.setOrCreate<string>('returnBrowserChain', '');
        logInfo('GoHome return-to-browser consume');
        if (backUrl.length > 0) {
          // r470：不切页签，恢复页直接压在首页之上（见上方注）。压栈后
          // Home 目标页 onHidden 的作废段面对的已是消费完的状态，无副作用
          NavStore.push('BrowserLite', { url: backUrl, scrollY: `${backScrollY}`, chain: backChain });
          logInfo(`GoHome return page restore: ${redactUrlForLog(backUrl)} @${backScrollY}`);
          return true;
        }
        // 无交接兜底（r468 口径）：切浏览页签。切法与点按页签同款：先自增
        // multiSelectExitSignal（onChange 对任何切页签都发的既有信号），
        // 再记程序切换目标、落 selectedTab 驱动 HdsTabs 切过去；随后
        // onChange 的同值回调据目标判为程序切换、守卫跳过其余信号，
        // 不重复发；再经控制器 changeIndex 双保险（r396）
        const n: number = AppStorage.get<number>('multiSelectExitSignal') ?? 0;
        AppStorage.setOrCreate<number>('multiSelectExitSignal', n + 1);
        this.lastSignalTabTarget = 2;
        this.markTabVisited(2);
        this.selectedTab = 2;
        this.tabsController.changeIndex(2);
        return true;
      }
    }
    if (this.selectedTab === 1) {
      const ms: boolean = AppStorage.get<boolean>('filesMultiSelect') ?? false;
      if (ms) {
        const n: number = AppStorage.get<number>('filesMultiExit') ?? 0;
        AppStorage.setOrCreate<number>('filesMultiExit', n + 1);
        return true;
      }
    }
    // 设置页签的子菜单开着时，先回分组主菜单，不直接退出应用
    if (this.selectedTab === 3) {
      const sub: string = AppStorage.get<string>('settingsSubMenu') ?? '';
      if (sub.length > 0) {
        AppStorage.setOrCreate<string>('settingsSubMenu', '');
        return true;
      }
    }
    return false;
  }

  /** 页签图标（官方 fill Symbol，22vp）：常态跟随主题弱化色、选中蓝，交给 HdsTabs 原生项渲染 */
  private tabSymbol(icon: Resource, color: string): SymbolGlyphModifier {
    const m: SymbolGlyphModifier = new SymbolGlyphModifier(icon);
    m.fontColor([color]);
    m.fontSize(22);
    return m;
  }

  /**
   * 页签项（原生 BottomTabBarStyle）：图标+文字上下排，选中蓝图标蓝字、
   * 未选中弱化色，与 r279 自绘项的配色尺寸一致；选中高亮的光效滑动是
   * HdsTabs 对原生项的内置渲染，不再自绘胶囊。
   */
  @Builder
  private mainTabItem(icon: Resource, label: string, index: number) {
    Column({ space: 2 }) {
      SymbolGlyph(icon).fontSize(22).fontColor([this.selectedTab === index ? '#007AFF' : Theme.muted()])
      Text(label).fontSize(11).fontColor(this.selectedTab === index ? '#007AFF' : Theme.muted())
    }.justifyContent(FlexAlign.Center).width('100%').height(64).translate({ y: -5 })
  }

  /**
   * r293：标题栏居中标题（经 content.stackBuilder 放进原生标题栏的 stack 层）。
   * 字号/字重/颜色对齐原生 mainTitle 的观感（20vp 粗体、Theme.text()，与应用内
   * 页眉标题一致）；整宽 + TextAlign.Center 保证是屏幕真居中（这 10 页都隐藏了
   * 返回钮、也没有菜单，stack 层即整条标题栏宽度）；外层 hitTestBehavior None，
   * 不拦截标题栏自身的触摸。
   */
  /** r888：二级页返回钮——原生 hideBackButton(false) 在 stackBuilder
   * 自定义标题下真机不渲染（用户实证所有二级页都没有），改自绘：
   * 左上角 40 圆钮，颜色照首页「多选」钮（Theme.text 字形 + controlBorder
   * 描边 + 透明底），材质复用底栏同一 Theme.barMaterial() 实例（沉浸
   * 光感与底栏一致）；Toggle(Button) 宿主是内容区/标题栏都生效的
   * 官方材质位（r825 同款）。点按 NavStore.pop，与侧滑返回同路。 */
  @Builder
  private backButton() {
    Toggle({ type: ToggleType.Button, isOn: $$this.backToggleOn }) {
      SymbolGlyph($r('sys.symbol.chevron_left')).fontSize(18).fontColor([Theme.text()])
    }.width(40).height(40).borderRadius(20)
    .selectedColor(Color.Transparent).backgroundColor(Color.Transparent)
    .border({ width: 1, color: Theme.controlBorder() })
    .systemMaterial(Theme.barMaterial())
    .onChange(() => {
      this.backToggleOn = false;
      // 与 Settings 目标页 onBackPressed 同规则：设置子菜单开着先关子菜单
      const names: string[] = NavStore.stack.getAllPathName();
      const top: string = names.length > 0 ? names[names.length - 1] : '';
      const sub: string = AppStorage.get<string>('settingsSubMenu') ?? '';
      if (top === 'Settings' && sub.length > 0) {
        AppStorage.setOrCreate<string>('settingsSubMenu', '');
        return;
      }
      NavStore.pop();
    })
  }

  /** r888：无原生标题栏二级页的返回钮浮层（左上角，状态栏避让与各页
   * 页眉同口径 topInsetVp+8）；只占钮本身区域，不拦页面其余触摸 */
  @Builder
  private backButtonOverlay() {
    Row() {
      this.backButton()
    }.padding({ left: 16, top: this.topInsetVp + 8 })
  }

  @Builder
  private centeredBarTitle(title: string) {
    Stack({ alignContent: Alignment.Center }) {
      Text(title)
        .fontSize(20)
        .fontWeight(FontWeight.Bold)
        .fontColor(Theme.text())
        .textAlign(TextAlign.Center)
        .padding({ left: 64, right: 64 })
        .width('100%')
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .hitTestBehavior(HitTestMode.None)
      Row() {
        this.backButton()
        Blank().hitTestBehavior(HitTestMode.None)
      }.padding({ left: 16, right: 16 }).width('100%').height('100%')
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .height('100%')
  }

  /**
   * r364：标题栏点按 → 首页的窄信号桥（与 r353 同款）：只自增 AppStorage
   * 计数，状态与动作仍归 HomeTab 所有（其 @Watch 带 lastValue 守卫后执行与
   * 原页内钮完全相同的处理）。
   */
  private bumpHomeSignal(key: string): void {
    const n: number = AppStorage.get<number>(key) ?? 0;
    AppStorage.setOrCreate<number>(key, n + 1);
  }

  /** r800 恢复：计数原地改分段文案（@Observed 选项，文案未变不写） */
  private onHomeBarCountsChanged(): void {
    const dl: string = `下载中(${this.barDlCount})`;
    const comp: string = `已完成(${this.barCompCount})`;
    if (this.homeSegmentOptions.buttons.length >= 2) {
      if (this.homeSegmentOptions.buttons[0].text !== dl) {
        this.homeSegmentOptions.buttons[0].text = dl;
      }
      if (this.homeSegmentOptions.buttons[1].text !== comp) {
        this.homeSegmentOptions.buttons[1].text = comp;
      }
    }
  }

  private onFilesBarCountsChanged(): void {
    const texts: string[] = [
      `全部(${this.barFilesCountAll})`, `视频(${this.barFilesCountVideo})`,
      `照片(${this.barFilesCountPhoto})`, `音频(${this.barFilesCountAudio})`,
      `其他(${this.barFilesCountOther})`
    ];
    for (let i = 0; i < texts.length && i < this.filesSegmentOptions.buttons.length; i++) {
      if (this.filesSegmentOptions.buttons[i].text !== texts[i]) {
        this.filesSegmentOptions.buttons[i].text = texts[i];
      }
    }
  }

  /** r364：HomeTab 回发布的分段下标 → 对齐标题栏分段选中态。守卫：点按时
   * $$ 绑定已先把 homeSegmentIndexes 写成同值，回发布到达时同值不重复赋值；
   * 本方法从不写 AppStorage，无反馈环 */
  private onHomeBarSegmentIndexChanged(): void {
    if (this.homeSegmentIndexes.length < 1 || this.homeSegmentIndexes[0] !== this.barSegmentIndex) {
      this.homeSegmentIndexes = [this.barSegmentIndex];
    }
  }


  /** r427：筛选键 ↔ 分段下标（与 FileListView 的同名映射逐项一致） */
  private filesFilterIndexOf(key: string): number {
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

  private filesFilterKeyAt(index: number): string {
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

  /** r427：FileListView 回发布的筛选键 → 对齐标题栏文件分段选中态。
   * 守卫与 onHomeBarSegmentIndexChanged 同款：点按时 $$ 绑定已先把
   * filesSegmentIndexes 写成同值，回发布到达时同值不重复赋值；
   * 本方法从不写 AppStorage，无反馈环 */
  private onFilesBarFilterKindChanged(): void {
    const idx: number = this.filesFilterIndexOf(this.barFilesFilterKind);
    if (this.filesSegmentIndexes.length < 1 || this.filesSegmentIndexes[0] !== idx) {
      this.filesSegmentIndexes = [idx];
    }
  }

  /** r427：标题栏文件分段点按 → 落筛选键到 AppStorage 本体，FileListView
   * （页签形态）的 @Watch 消费后落其 filter 状态（与点按其页内分段的
   * onFilterSegmentClicked 同一落点、同一副作用） */
  private onFilesBarSegmentClicked(index: number): void {
    AppStorage.setOrCreate<string>('filesFilterKind', this.filesFilterKeyAt(index));
  }

  /** r394（追加）：首页进入多选 → “回浏览器”武装作废。多选期间返回先退
   * 多选是既有规则（handleRootBack 的首页分支在消费判断之前先处理多选）；
   * 若不作废，用户退出多选后再按返回会意外跳去浏览页签，而不是按平常
   * 退出应用 */
  private onHomeMultiSelectChanged(): void {
    if (this.barMultiSelect) {
      // r469：作废走统一出口（连 ↓ 交接一并清，见 disarmReturnToBrowser）
      this.disarmReturnToBrowser();
    }
    // r451：进出多选都复位滚动隐藏——多选期间显隐由多选判据独占，
    // 滚动隐藏状态不得进出多选（页面侧跟踪器在多选期间亦自复位）
    AppStorage.setOrCreate<boolean>('tabBarScrollHidden', false);
    // r404：首页多选态变化 → 校准页签栏显隐（r417 恢复隐藏版，见 syncTabBarVisibility）
    this.syncTabBarVisibility();
  }

  /** r404：文件页多选态变化 → 校准页签栏显隐（r417 恢复隐藏版） */
  private onFilesMultiSelectChanged(): void {
    // r451：同 onHomeMultiSelectChanged，进出多选复位滚动隐藏
    AppStorage.setOrCreate<boolean>('tabBarScrollHidden', false);
    this.syncTabBarVisibility();
  }

  /** r451：滚动隐藏桥变化 → 校准页签栏显隐（判定合并见 syncTabBarVisibility） */
  private onTabBarScrollHiddenChanged(): void {
    this.syncTabBarVisibility();
  }

  /** r424：Home 目标页标题栏的滚动绑定按当前页签取——destinationBuilder
   * 读 selectedTab（@State）重建时本方法随之重算：首页绑首页 List、文件
   * 绑文件 List、设置绑设置 Scroll；浏览页签无 ArkUI Scroller（起始页
   * 是不滚动的 Column），回退绑首页实例（r486 起栏在该页签也显示，
   * 绑定仍无实际作用、仅占位：起始页不滚动，栏的渐变模糊不触发） */
  private homeBarScrollables(): Scroller[] {
    if (this.selectedTab === 1) {
      return [TabScrollers.files];
    }
    if (this.selectedTab === 3) {
      return [TabScrollers.settings];
    }
    return [TabScrollers.home];
  }

  /** r417：多选时隐藏页签栏（恢复 r404 形态，用户最终拍板）——判据：
   * 应隐藏 =（当前页签是首页且首页多选中）或（当前页签是文件且文件多
   * 选中）。隐藏/恢复走控制器 applyHideAnimation / applyShowAnimation
   * （HdsAnimationMode.SCROLL_ANIMATION，与 r404 真机定版同式；r404
   * 真机实证整栏干净收起、恢复干净）。操作条本体不在本页：两页各自在
   * 根 Stack 底部直挂 MultiSelectBarHost（r433 起为 HdsTabs 宿主的真
   * 材质悬浮栏，距底与本栏 barBottomMargin 同式），栏收起后操作条正
   * 落在原页签栏位。
   * 调用点与 r404 版相同：两页多选镜像的 Watch、HdsTabs.onChange（切
   * 页签改变判定输入）、Home 目标页 onShown（压栈返回兜底——多选态在
   * 被盖住期间变化时 @Watch 可能被吸收，r395/r396 教训；本方法直读
   * @StorageProp 当前值判定）。tabBarHiddenApplied 守卫保证幂等：判定
   * 未变不重复调控制器。
   * 历史：r410–r416 本方法曾改道 HdsTabs 迷你栏（applyMiniBarStyle
   * EXPAND/COLLAPSE + 按需装配 + msBarPage 通道），r417 整套删除——
   * 迷你栏与页签栏是 56↔253.7 此消彼长的双段式（真机日志实证），变
   * 不成单条胶囊，用户拍板回本形态，细节见各版构建日志。 */
  private syncTabBarVisibility(): void {
    // r451：判据并入滚动隐藏（滑到底部才隐藏、离开底部恢复，各页签列表的
    // TabBarScrollHideTracker 经 'tabBarScrollHidden' 桥发布）。优先序：
    // 多选判据在前——多选期间桥已被复位为 false（进出多选的 Watch 与
    // 切页签的 onChange 都先复位该键、页面侧跟踪器多选期间亦自复位），
    // 故并集判定下多选恒独占、滚动隐藏不进出多选；浏览页签无 ArkUI
    // Scroller、无人写桥，到达该页签时 onChange 已复位，栏保持常显
    // （与本版之前行为一致）
    const hide: boolean = (this.selectedTab === 0 && this.barMultiSelect) ||
      (this.selectedTab === 1 && this.barFilesMultiSelect) || this.barScrollHidden ||
      (this.selectedTab === 3 && this.barSettingsSubMenu !== ''); // r862 设置二级页全部无底栏
    if (hide === this.tabBarHiddenApplied) {
      return;
    }
    this.tabBarHiddenApplied = hide;
    this.tabBarHidden = hide; // r820 底栏本体 translate/opacity 动画（见 homeTabsContent）
  }

  /**
   * r364：首页标题行（标题栏 content.stackBuilder 托管；r366 起托管位置为
   * Home 目标页的标题栏，形态与桥接不变）——形态逐项照搬
   * r363 页内浮带的标题行：左标题 20 粗体 layoutWeight 占位；右侧多选 Chip
   * + ··· 圆钮（40×40、圆角 20、字形 18、controlBorder 描边；r430 起搜索
   * 圆钮已删——搜索框改常驻标题栏 bottomBuilder，见 homeBarSearchRow）；
   * 多选时整行换「已选 N 个」+ 全选胶囊（与原带内分支同款）。与 r353 的
   * 差别：不用原生 menu 小项，整行都是原形态的真控件，点按经
   * bumpHomeSignal 回 HomeTab 执行原处理。
   * 材质配方（聚合技能组件参考的实证式样，本版细化）：圆钮 / 全选胶囊底色
   * 透明、不挂背景模糊，.systemMaterial(THIN 令牌，interactive) 挂在属性
   * 链最后——标题栏是 HDS 托管面，通用 systemMaterial 在此在作用域内
   * （与页内 r357–r363 的 out of scope 相反）；Chip 走其
   * backgroundSystemMaterial 选项（同 THIN 令牌）。colorInvert 只影响
   * 资源色、本应用颜色全硬编码，不引入。
   */
  @Builder
  private homeBarTitleRow() {
    Row({ space: 8 }) {
      if (this.barMultiSelect) {
        Text(`已选 ${this.barSelectedCount} 个`).fontSize(20).fontWeight(FontWeight.Bold)
          .fontColor(Theme.text()).layoutWeight(1)
        Button(this.barAllSelected ? '取消全选' : '全选').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40)
          .borderRadius(20).fontSize(13).fontColor(Theme.text())
          .backgroundColor(Color.Transparent)
          .enabled(this.barVisibleCount > 0)
          .opacity(this.barVisibleCount > 0 ? 1 : 0.5)
          .systemMaterial(Theme.segmentMaterial())
          .onClick(() => {
            this.bumpHomeSignal('homeSelectAllSignal');
          })
      } else {
        Text('首页').fontSize(20).fontWeight(FontWeight.Bold).fontColor(Theme.text()).layoutWeight(1)
        Chip({
          label: { text: '多选', fontSize: 13, fontColor: Theme.text() },
          allowClose: false,
          size: { height: 40 },
          padding: { start: LengthMetrics.vp(18), end: LengthMetrics.vp(18) },
          borderRadius: 20,
          backgroundColor: Color.Transparent, // r821 轨道默认底色盖材质，透明后真材质才透
          backgroundSystemMaterial: Theme.segmentMaterial(),
          onClicked: () => {
            this.bumpHomeSignal('homeMultiSelectToggleSignal');
          }
        })
        Button() {
          SymbolGlyph($r('sys.symbol.ellipsis_circle')).fontSize(18).fontColor([Theme.text()])
        }.border({ width: 1, color: Theme.controlBorder() }).width(40).height(40).borderRadius(20)
        .backgroundColor(Color.Transparent)
        .systemMaterial(Theme.segmentMaterial())
        .onClick(() => {
          this.bumpHomeSignal('homeMoreMenuSignal');
        })
      }
    }.padding({ left: 16, right: 16 }).width('100%').height('100%').alignItems(VerticalAlign.Center)
  }

  /** r405：标题行按页签分派（Home 目标页标题栏 stackBuilder 托管）：首页走
   * homeBarTitleRow、文件走 filesBarTitleRow。selectedTab 是 @State 且
   * hideTitleBar 同读它，切页签时本构建器随之重渲染换行。
   * r424：设置页签加入分派（settingsBarTitleRow）
   * r486：浏览页签加入分派（browseBarTitleRow，四页签标题齐全） */
  @Builder
  private tabBarTitleRow() {
    if (this.selectedTab === 1) {
      this.filesBarTitleRow();
    } else if (this.selectedTab === 2) {
      this.browseBarTitleRow();
    } else if (this.selectedTab === 3) {
      this.settingsBarTitleRow();
    } else {
      this.homeBarTitleRow();
    }
  }

  /**
   * r486：浏览页签标题行（用户定版：四页签大字标题同款补齐）——形态与
   * homeBarTitleRow / filesBarTitleRow 的标题部分逐项一致（左标题 20
   * 粗体、Theme.text()、行 padding 左右 16、整行高占满栏）。本行只有
   * 标题、没有右侧钮：起始页的 ⋯ 钮在 BrowseTab 内容层里（r476 起的
   * Toggle 真材质宿主，不搬家），其位置（顶距 = 状态栏 + 12）正落在
   * 本栏标题带内、与标题左右相对不重叠；整行挂 HitTestMode.None
   * （centeredBarTitle 同款穿透式），不拦 ⋯ 的点按。
   */
  @Builder
  private browseBarTitleRow() {
    Row({ space: 8 }) {
      Text('浏览').fontSize(20).fontWeight(FontWeight.Bold).fontColor(Theme.text()).layoutWeight(1)
    }.padding({ left: 16, right: 16 }).width('100%').height('100%').alignItems(VerticalAlign.Center)
    .hitTestBehavior(HitTestMode.None)
  }

  /**
   * r425：设置页签标题行——刻意空置（用户两步纠正后的定版）。r424 版
   * 本行带居中标题（与 Settings 页内标题同屏重复，用户红圈要求删）+
   * 子菜单返回箭头；本版标题、箭头一并撤掉：任何状态下本栏都不渲染
   * 任何内容，只剩栏本身的材质与滚动渐变模糊。标题只留 Settings 页内
   * 一份（Scroll 内「设置 / 下载 / …」一行）；退出子菜单统一走系统
   * 返回手势——handleRootBack 在设置页签直读 AppStorage
   * 'settingsSubMenu'、非空即写空消费（与本行无关、原样保留）。本行
   * 只作 tabBarTitleRow 分派的空占位（页签 3 不落 homeBarTitleRow）。
   * r486：用户改版——四页签大字标题同款补齐，本行在**根层**（页内子
   * 菜单为空）渲染「设置」标题（形态与 home/files 标题部分逐项一致：
   * 左标题 20 粗体、Theme.text()、行 padding 左右 16）；r425 的空置
   * 只保留到页内子菜单一层：barSettingsSubMenu 非空时本行仍空置，
   * 子菜单的页内节标题（「下载」等）与侧滑退出一字不变。r424/r425
   * 当年删标题的前提（压栈形态页内有一份居中大标题同屏重复）在页签
   * 形态下并不存在——tabHosted 根层页内只有栏高占位、无标题行，
   * 本标题不构成重复；压栈目标页（Settings 独立页等）的栏不经本行，
   * 仍旧空栏，一字未动。
   */
  @Builder
  private settingsBarTitleRow() {
    if (this.barSettingsSubMenu === '') {
      Row({ space: 8 }) {
        Text('设置').fontSize(20).fontWeight(FontWeight.Bold).fontColor(Theme.text()).layoutWeight(1)
      }.padding({ left: 16, right: 16 }).width('100%').height('100%').alignItems(VerticalAlign.Center)
    }
  }

  /**
   * r405：文件页标题行（与 homeBarTitleRow 同托管位置、同材质配方）——
   * 文件页原自有页眉在内容区，组件级 systemMaterial 在内容区不渲染
   * （r403pre 真机实证），故整行搬进本托管标题栏：非多选态「文件」标题 +
   * 「多选」钮；多选态「已选 N 个」+ 全选 / 取消全选钮。状态本体归
   * FilesTab：渲染读镜像（barFilesMultiSelect / barFilesSelectedCount /
   * barFilesAllSelected），点按经计数信号回 FilesTab 消费
   * （'filesMultiEnterSignal' 进多选、'filesSelectAllSignal' 转
   * FileListView 的全选切换），与首页 bumpHomeSignal 桥同构（同一自增
   * 方法、只换键名）。「多选」钮用普通 Button 而非首页的 Chip：文件页原
   * 页眉即 Button 形态，配方（描边 / 内距 / 高 / 圆角 / 字号 / 底透明 /
   * systemMaterial THIN 链尾）与首页全选钮逐项一致。
   * 全选钮 enabled 取舍：首页版按可见数（barVisibleCount）禁用半透，
   * 文件页没有现成的可见数桥，本版常启用、不挂 enabled / opacity——
   * FileListView 对空可见列表的全选切换是无操作（isAllSelected 空表恒
   * false → selectAll 只映射空表），点按无副作用，不为此新造桥。
   */
  @Builder
  private filesBarTitleRow() {
    Row({ space: 8 }) {
      if (this.barFilesMultiSelect) {
        Text(`已选 ${this.barFilesSelectedCount} 个`).fontSize(20).fontWeight(FontWeight.Bold)
          .fontColor(Theme.text()).layoutWeight(1)
        Button(this.barFilesAllSelected ? '取消全选' : '全选').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40)
          .borderRadius(20).fontSize(13).fontColor(Theme.text())
          .backgroundColor(Color.Transparent)
          .systemMaterial(Theme.segmentMaterial())
          .onClick(() => {
            this.bumpHomeSignal('filesSelectAllSignal');
          })
      } else {
        Text('文件').fontSize(20).fontWeight(FontWeight.Bold).fontColor(Theme.text()).layoutWeight(1)
        Button('多选').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40)
          .borderRadius(20).fontSize(13).fontColor(Theme.text())
          .backgroundColor(Color.Transparent)
          .systemMaterial(Theme.segmentMaterial())
          .onClick(() => {
            this.bumpHomeSignal('filesMultiEnterSignal');
          })
      }
    }.padding({ left: 16, right: 16 }).width('100%').height('100%').alignItems(VerticalAlign.Center)
  }

  /**
   * r364：首页分段行（标题栏 content.bottomBuilder 托管；r366 起在 Home
   * 目标页标题栏，高 44 = r363
   * 页内分段行总高：轨道约 36 + 底距 8；DIRECTLY_SHOW 常显）。组件用 V1
   * capsule SegmentButton（r362 形态，理由见 homeSegmentOptions 注）；
   * 点按把下标经 'homeSegmentRequestIndex' 值键 + 'homeSegmentRequestSignal'
   * 信号送回 HomeTab 落状态，HomeTab 回发布 'homeBarSegmentIndex' 对齐
   * 选中态（点按当下 $$ 绑定已先行本地对齐）。轨道在 44 高内顶对齐
   * （Column 默认起始对齐），与页内时代轨道贴行首、下方留 8 一致。
   * r405：非首页页签渲染空（分段是首页专属）。
   * r406：bottomBuilder 高度改按页签取（首页 44 / 其余 0，见 titleBar 处
   * r406 注），r405 的 44vp 透明空带随之消除；本构建器非首页渲染空不变。
   */
  /**
   * r800 回退原生 SegmentButton 操作逻辑（用户定改回之前那样）：点按由
   * 组件原生处理（onItemClicked + $$ selectedIndexes），沉浸光感材质与
   * 光效由组件 backgroundSystemMaterial 自带；宽度 100% 与搜索框同宽
   * 居中（父行左右 12 边距与搜索行一致），选中胶囊原生可见。
   * 内容区 Swiper 左右滑切页保留，选中态经回发布对齐。
   */
  /** r809：落点 x → 档位。胶囊各档宽按文案长度估算占比（计数位数
   * 变化时占比随之微调），落点钳制在轨道内。 */
  private segmentIndexAt(isHome: boolean, globalX: number): number {
    const options: SegmentButtonOptions = isHome ? this.homeSegmentOptions : this.filesSegmentOptions;
    const count: number = options.buttons.length;
    const left: number = isHome ? this.homeSegGlobalX : this.filesSegGlobalX;
    const width: number = isHome ? this.homeSegWidth : this.filesSegWidth;
    if (count <= 0 || width <= 0) {
      return -1;
    }
    const weights: number[] = [];
    let total: number = 0;
    for (let i = 0; i < count; i++) {
      const raw: ResourceStr | undefined = options.buttons[i]?.text;
      const len: number = typeof raw === 'string' ? raw.length : 4;
      weights.push(len + 2);
      total += len + 2;
    }
    let x: number = globalX - left;
    if (x < 0) {
      x = 0;
    }
    if (x >= width) {
      x = width - 1;
    }
    let acc: number = 0;
    for (let i = 0; i < count; i++) {
      acc += weights[i] / total * width;
      if (x < acc) {
        return i;
      }
    }
    return count - 1;
  }

  /** r809：拖动松手切档，与点按同一落点；先同步选中态再发信号。
   * 松手后原生点按若迟到触发到旧档，300ms 内抑制（见 onItemClicked）。 */
  private onSegmentDragEnd(isHome: boolean, globalX: number): void {
    const index: number = this.segmentIndexAt(isHome, globalX);
    if (index < 0) {
      return;
    }
    this.segDragSuppressHome = isHome;
    this.segDragSuppressIndex = index;
    this.segDragSuppressUntil = Date.now() + 300;
    if (isHome) {
      this.homeSegmentIndexes = [index];
      AppStorage.setOrCreate<number>('homeSegmentRequestIndex', index);
      this.bumpHomeSignal('homeSegmentRequestSignal');
    } else {
      this.filesSegmentIndexes = [index];
      this.onFilesBarSegmentClicked(index);
    }
  }

  private segClickSuppressed(isHome: boolean, index: number): boolean {
    return Date.now() < this.segDragSuppressUntil && this.segDragSuppressHome === isHome &&
      index !== this.segDragSuppressIndex;
  }

  @Builder
  private segmentTrack(isHome: boolean) {
    // r825：分段改 Toggle(Button) 真材质宿主（官方生效位，同 BrowseTab 搜索壳），
    // 材质直接复用底栏 Theme.barMaterial() 同一缓存实例；原 HDS bottomBuilder
    // 内 SegmentButton 自带 backgroundSystemMaterial 真机不透（与底栏观感不一致）。
    // 横向 Pan 改 priorityGesture：拖动松手切档照旧，且不穿透带动下方任务卡左滑。
    if (isHome) {
      Toggle({ type: ToggleType.Button, isOn: $$this.homeSegmentToggleOn }) {
        SegmentButton({
          options: this.homeSegmentOptions,
          selectedIndexes: $homeSegmentIndexes,
          onItemClicked: (index: number) => {
            if (this.segClickSuppressed(true, index)) {
              this.homeSegmentIndexes = [this.segDragSuppressIndex];
              return;
            }
            AppStorage.setOrCreate<number>('homeSegmentRequestIndex', index);
            this.bumpHomeSignal('homeSegmentRequestSignal');
          }
        }).width('100%').height(36)
        .onAreaChange((oldArea: Area, newArea: Area) => {
          this.homeSegGlobalX = Number(newArea.globalPosition.x);
          this.homeSegWidth = Number(newArea.width);
        })
      }.width('100%').height(36).borderRadius(18)
      .selectedColor(Color.Transparent)
      .backgroundColor(Color.Transparent)
      .systemMaterial(Theme.barMaterial())
      .onChange(() => { this.homeSegmentToggleOn = false; })
      .priorityGesture(
        PanGesture({ fingers: 1, direction: PanDirection.Horizontal, distance: 12 })
          .onActionEnd((event: GestureEvent) => {
            if (event.fingerList.length > 0) {
              this.onSegmentDragEnd(true, event.fingerList[0].globalX);
            }
          })
      )
    } else {
      Toggle({ type: ToggleType.Button, isOn: $$this.filesSegmentToggleOn }) {
        SegmentButton({
          options: this.filesSegmentOptions,
          selectedIndexes: $filesSegmentIndexes,
          onItemClicked: (index: number) => {
            if (this.segClickSuppressed(false, index)) {
              this.filesSegmentIndexes = [this.segDragSuppressIndex];
              return;
            }
            this.onFilesBarSegmentClicked(index);
          }
        }).width('100%').height(36)
        .onAreaChange((oldArea: Area, newArea: Area) => {
          this.filesSegGlobalX = Number(newArea.globalPosition.x);
          this.filesSegWidth = Number(newArea.width);
        })
      }.width('100%').height(36).borderRadius(18)
      .selectedColor(Color.Transparent)
      .backgroundColor(Color.Transparent)
      .systemMaterial(Theme.barMaterial())
      .onChange(() => { this.filesSegmentToggleOn = false; })
      .priorityGesture(
        PanGesture({ fingers: 1, direction: PanDirection.Horizontal, distance: 12 })
          .onActionEnd((event: GestureEvent) => {
            if (event.fingerList.length > 0) {
              this.onSegmentDragEnd(false, event.fingerList[0].globalX);
            }
          })
      )
    }
  }

  @Builder
  private homeBarSegmentRow() {
    // r801 e6之前原样：Column左右16边距，分段自然尺寸
    // r810：轨道在 44 高行内底对齐——上方留 8（与文件页搜索框上距
    // 一致），下方搜索行上边距 8 即分段与搜索框间隔，与文件页
    // 搜索框下边距 8 同为 8vp；此前顶对齐使行底空隙 8 与搜索行
    // 上边距 8 叠加成 16vp。总高仍 100（8+36+8+40+8），与文件页
    // 镜像一致（8+40+8+36+8）。
    Column() {
      if (this.selectedTab === 0) {
        this.segmentTrack(true);
      }
    }.padding({ left: 16, right: 16 }).width('100%').height('100%')
    .justifyContent(FlexAlign.End)
  }

  /** r427：标题栏 bottomBuilder 按页签分派（与 tabBarTitleRow 同式）：
   * 首页走 homeBarSegmentRow、文件走 filesBarBottom。高度在 titleBar 处
   * 按页签取（首页 44 / 文件 FILES_BAR_BOTTOM_HEIGHT / 其余 0）
   * r430：首页改为分段行 + 搜索行两行组（homeBarSegmentRow 高 44 的
   * 包裹列 + homeBarSearchRow 高 56），高度改 HOME_BAR_BOTTOM_HEIGHT
   * （100）；分段构建器自身带 height('100%')，故先落进 44 高的包裹列
   * 再叠搜索行，与单独托管时几何一致 */
  @Builder
  private tabBarBottomRow() {
    if (this.selectedTab === 1) {
      this.filesBarBottom();
    } else if (this.selectedTab === 0) {
      Column() {
        Column() {
          this.homeBarSegmentRow();
        }.width('100%').height(44)
        this.homeBarSearchRow();
      }.width('100%').height('100%')
    } else {
      this.homeBarSegmentRow();
    }
  }

  /**
   * r430：首页标题栏搜索行（bottomBuilder 两行组的第二行，高 56 = 上 8
   * + 框 40 + 下 8，与 filesBarBottom 搜索区同度量）——用户定版：删
   * 标题行 🔍 钮，搜索框固定在页面上、位置和文件页一样（住进标题栏
   * 常驻，不再随列表滚走）。形态与桥接照 filesBarBottom 搜索行复刻：
   * 点按激活制（r417）——未激活只渲染同几何占位行（药丸容器：r431
   * 起只挂 systemMaterial 沉浸材质、无底色无描边 + 圆角 20，内含 magnifyingglass 字形与占位文
   * 案，逐项照搬原 HomeTab 页内 searchRow 的内容与度量），点按写
   * 'homeSearchArmed' 挂真框并约 50ms 后 requestFocus
   * ('homeBarSearchInput'，与文件页 'filesBarSearchInput' 分开避免同
   * id 含糊）；真框本体是药丸容器内的无边 TextInput（与原页内行同
   * 式：字形在左、输入区透明无边），关键词写 'homeKeyword'、✕ 清空
   * 同键（✕ 沿 filesBarBottom 式样置药丸外侧 36×36 玻璃钮）。状态本
   * 体归 HomeTab（searchKeyword），本行只读渲染 + 写回 AppStorage 本
   * 体（barHomeKeyword / barHomeSearchArmed 镜像字段）。
   */
  @Builder
  private homeBarSearchRow() {
    Row({ space: 8 }) {
      if (this.barHomeSearchArmed) {
        // r825：搜索框 Toggle 真材质宿主，材质复用底栏 barMaterial 同一实例
        Toggle({ type: ToggleType.Button, isOn: $$this.homeSearchToggleOn }) {
          Row({ space: 8 }) {
            SymbolGlyph($r('sys.symbol.magnifyingglass')).fontSize(16).fontColor([Theme.muted()])
            TextInput({ placeholder: '搜索任务名', text: this.barHomeKeyword })
              .id('homeBarSearchInput')
              .layoutWeight(1).height(40).backgroundColor(Color.Transparent).border({ width: 0 })
              .fontColor(Theme.text()).placeholderColor(Theme.muted())
              .onChange((v: string) => {
                AppStorage.setOrCreate<string>('homeKeyword', v);
              })
          }.padding({ left: 16, right: 16 }).width('100%').height(40)
        }.layoutWeight(1).height(40).borderRadius(20)
        .selectedColor(Color.Transparent).backgroundColor(Color.Transparent)
        .systemMaterial(Theme.barMaterial())
        .onChange(() => { this.homeSearchToggleOn = false; })
        .priorityGesture(PanGesture({ fingers: 1, direction: PanDirection.Horizontal, distance: 12 }))
      } else {
        // r417 点按激活占位行：与真框同几何（药丸容器 + 字形 + 文案），
        // 不可聚焦；点按写激活标记挂真框、约 50ms 后显式 requestFocus。
        // 有关键词时照样显示关键词（与 filesBarBottom 占位行同规则）
        Toggle({ type: ToggleType.Button, isOn: $$this.homeSearchToggleOn }) {
          Row({ space: 8 }) {
            SymbolGlyph($r('sys.symbol.magnifyingglass')).fontSize(16).fontColor([Theme.muted()])
            Text(this.barHomeKeyword.length > 0 ? this.barHomeKeyword : '搜索任务名').fontSize(16)
              .fontColor(this.barHomeKeyword.length > 0 ? Theme.text() : Theme.muted())
              .layoutWeight(1)
          }.height(40).padding({ left: 16, right: 16 }).width('100%')
          .alignItems(VerticalAlign.Center)
        }.layoutWeight(1).height(40).borderRadius(20)
        .selectedColor(Color.Transparent).backgroundColor(Color.Transparent)
        .systemMaterial(Theme.barMaterial())
        .onChange((isOn: boolean) => {
          this.homeSearchToggleOn = false;
          if (isOn) {
            AppStorage.setOrCreate<boolean>('homeSearchArmed', true);
            this.requestBarSearchFocus(0, 'homeSearchArmed', 'homeBarSearchInput');
            logInfo('首页搜索框已点按激活（Toggle 宿主）');
          }
        })
        .priorityGesture(PanGesture({ fingers: 1, direction: PanDirection.Horizontal, distance: 12 }))
      }
      if (this.barHomeKeyword.length > 0) {
        Toggle({ type: ToggleType.Button, isOn: $$this.homeSearchClearToggleOn }) {
          Text('✕').fontSize(14).fontColor(Theme.text())
        }.width(36).height(36).borderRadius(18)
        .selectedColor(Color.Transparent).backgroundColor(Color.Transparent)
        .border({ width: 1, color: Theme.controlBorder() })
        .systemMaterial(Theme.barMaterial())
        .onChange((isOn: boolean) => {
          this.homeSearchClearToggleOn = false;
          if (isOn) {
            AppStorage.setOrCreate<string>('homeKeyword', '');
          }
        })
      }
    }.padding({ left: 16, right: 16, top: 8, bottom: 8 }).width('100%')
  }

  /**
   * r427：文件页标题栏底行组（Home 目标页标题栏 content.bottomBuilder
   * 托管，高 FILES_BAR_BOTTOM_HEIGHT = 100）——搜索行 + 筛选分段行，
   * 与首页分段行同托管位置、同系统材质（用户定版：文件页要与首页
   * 一模一样的效果；r425/r426 的内容区自绘玻璃带是 ArkUI
   * backgroundEffect、与系统材质观感不同，真机被否，本版整带删除、
   * 两行搬进本栏）。两行的度量与 FileListView 页内版逐项一致（搜索区
   * 56 = 上 8 + 框 40 + 下 8；分段区 44 = 轨道约 36 + 下 8）。
   * 状态本体归 FileListView（页签形态），本行只读渲染 + 写回 AppStorage
   * 本体（桥键见字段注）：搜索框 id 用 'filesBarSearchInput'（与详细
   * 信息页页内框的 'filesSearchInput' 分开——两框同 id 时编译器报重复、
   * focusControl 按 id 派发也会含糊；各自占位行点按时按各自 id
   * requestFocus，落点确定）；点按激活制（r417）原样复刻——
   * 未激活时只渲染同几何占位行，点按才写 'filesSearchArmed' 挂真框并
   * requestFocus；关键词写 'filesKeyword'、✕ 清空同键；分段点按经
   * onFilesBarSegmentClicked 落 'filesFilterKind'，选中态由
   * onFilesBarFilterKindChanged 回发布对齐、计数文案由
   * onFilesBarCountsChanged 原地改字。多选态下两行常驻（与首页分段
   * 多选时常驻一致），不随多选隐藏。
   */
  @Builder
  private filesBarBottom() {
    Column() {
      // 搜索行（文件名过滤，带清除 ✕）——与 FileListView 页内版逐项同源
      Row({ space: 8 }) {
        if (this.barFilesSearchArmed) {
          Toggle({ type: ToggleType.Button, isOn: $$this.filesSearchToggleOn }) {
            TextInput({ placeholder: '搜索文件名', text: this.barFilesKeyword }).height(40).borderRadius(20)
              .id('filesBarSearchInput')
              .padding({ left: 16, right: 12 }).width('100%')
              .backgroundColor(Color.Transparent).border({ width: 0 })
              .placeholderColor('#8E8E93').fontColor(Theme.text())
              .onChange((value: string) => {
                AppStorage.setOrCreate<string>('filesKeyword', value);
              })
          }.layoutWeight(1).height(40).borderRadius(20)
          .selectedColor(Color.Transparent).backgroundColor(Color.Transparent)
          .systemMaterial(Theme.barMaterial())
          .onChange(() => { this.filesSearchToggleOn = false; })
          .priorityGesture(PanGesture({ fingers: 1, direction: PanDirection.Horizontal, distance: 12 }))
        } else {
          // r417 点按激活占位行：与真框同几何、同材质（r431 起真框与
          // 占位行都只挂 systemMaterial 沉浸材质、无底色无描边），不可聚焦；点按
          // 写激活标记挂真框、约 50ms 后显式 requestFocus（等真框挂载
          // 落位，与页内版同时延同落点）。有关键词时照样显示关键词
          Toggle({ type: ToggleType.Button, isOn: $$this.filesSearchToggleOn }) {
            Row() {
              Text(this.barFilesKeyword.length > 0 ? this.barFilesKeyword : '搜索文件名').fontSize(16)
                .fontColor(this.barFilesKeyword.length > 0 ? Theme.text() : '#8E8E93')
            }.height(40).padding({ left: 16, right: 12 }).width('100%')
            .alignItems(VerticalAlign.Center)
          }.layoutWeight(1).height(40).borderRadius(20)
          .selectedColor(Color.Transparent).backgroundColor(Color.Transparent)
          .systemMaterial(Theme.barMaterial())
          .onChange((isOn: boolean) => {
            this.filesSearchToggleOn = false;
            if (isOn) {
              AppStorage.setOrCreate<boolean>('filesSearchArmed', true);
              this.requestBarSearchFocus(1, 'filesSearchArmed', 'filesBarSearchInput');
              logInfo('文件页搜索框已点按激活（Toggle 宿主）');
            }
          })
          .priorityGesture(PanGesture({ fingers: 1, direction: PanDirection.Horizontal, distance: 12 }))
        }
        if (this.barFilesKeyword.length > 0) {
          Toggle({ type: ToggleType.Button, isOn: $$this.filesSearchClearToggleOn }) {
            Text('✕').fontSize(14).fontColor(Theme.text())
          }.width(36).height(36).borderRadius(18)
          .selectedColor(Color.Transparent).backgroundColor(Color.Transparent)
          .border({ width: 1, color: Theme.controlBorder() })
          .systemMaterial(Theme.barMaterial())
          .onChange((isOn: boolean) => {
            this.filesSearchClearToggleOn = false;
            if (isOn) {
              AppStorage.setOrCreate<string>('filesKeyword', '');
            }
          })
        }
      }.padding({ left: 16, right: 16, top: 8, bottom: 8 }).width('100%')
      // 筛选分段行（r785 自绘同首页，选中黑底白字定版不变）
      Row() {
        this.segmentTrack(false);
      }.padding({ left: 16, right: 16, bottom: 8 }).width('100%')
    }.width('100%').height('100%')
  }

  /** 悬浮栏样式组装（原 homeTabsContent 里的内联字面量抽成方法；build 期
   * 调用，内部读的 bottomInsetVp 仍是渲染依赖，语义与内联时一致）。
   * 浮动样式 + 真材质：材质走 HDS 的 SystemMaterialParams（类型 IMMERSIVE、
   * 档位映射设置里的沉浸光感厚度，见 Theme.hdsBarMaterialParams）。
   * r417：r410–r416 的 miniBar 字段整段删除（迷你栏路线推翻，见文件头
   * r417 注），样式回到 r404 时代的纯页签栏配置。 */
  /**
   * r366：四页签宿主（原 build() 根内容整树原样迁入，成为 'Home' 目标页的内容）。
   * 注：HdsTabsOptions 的 index 不支持 $$ 双向绑定语法（编译器不认），
   * 用单向 index + onChange 同步（点按是主要的切换来源，onChange 必达）。
   * r396：另挂 tabsController——程序切页签（跳首页 / 回浏览器）走
   * selectedTab 落值 + controller.changeIndex 双路（见 tabsController 字段注）
   */
  @Builder
  private homeTabsContent() {
    // r820：内容与底栏解耦——内容四页签常驻 Stack（visited 后不卸载、切页签只切可见性，
    // 状态/滚动不丢）；底栏用与浏览器底栏逐项同款的 ArkUI Tabs 悬浮宿主：
    // barPosition End + barOverlap + FloatingTabBarStyle.systemMaterial=Theme.barMaterial()
    // + barSideMargin 24 + barBottomMargin max(避让,28)+8 + maskColor 透明。
    // 这是官方真材质生效位，通透/流光与浏览器底栏同源；原 HdsTabs 是另一套渲染、参数改了也不透。
    Stack({ alignContent: Alignment.Bottom }) {
      if (this.visitedTabs[0]) {
        Column() { HomeTab() }.width('100%').height('100%')
          .visibility(this.selectedTab === 0 ? Visibility.Visible : Visibility.Hidden)
      }
      if (this.visitedTabs[1]) {
        Column() { FilesTab() }.width('100%').height('100%')
          .visibility(this.selectedTab === 1 ? Visibility.Visible : Visibility.Hidden)
      }
      if (this.visitedTabs[2]) {
        Column() { BrowseTab() }.width('100%').height('100%')
          .visibility(this.selectedTab === 2 ? Visibility.Visible : Visibility.Hidden)
      }
      if (this.visitedTabs[3]) {
        Column() { Settings({ bottomPadding: 132, tabHosted: true }) }.width('100%').height('100%')
          .visibility(this.selectedTab === 3 ? Visibility.Visible : Visibility.Hidden)
      }
      // r825：分段/搜索两行移出 HDS bottomBuilder（Toggle 在其内曾破坏标题栏测量，
      // 且 SegmentButton/Row 自带材质在该宿主下不透），改内容层浮层 Toggle 真材质宿主；
      // 几何不变：标题带 56 之下 100 高，内容占位 barSpacerH/barTopInset 不动。
      // 容器 Transparent：空白处触摸穿透列表，只有分段/搜索胶囊本体接手势。
      if (this.selectedTab === 0 || this.selectedTab === 1) {
        Column() {
          Blank().height(this.topInsetVp + 56).width('100%').hitTestBehavior(HitTestMode.None)
          Column() {
            this.tabBarBottomRow();
          }.width('100%').height(this.selectedTab === 0 ? HOME_BAR_BOTTOM_HEIGHT : FILES_BAR_BOTTOM_HEIGHT)
          .hitTestBehavior(HitTestMode.Transparent)
        }.width('100%').height(this.topInsetVp + 56 + 100)
        .position({ x: 0, y: 0 })
        .hitTestBehavior(HitTestMode.Transparent)
      }
      Tabs({ barPosition: BarPosition.End, index: this.selectedTab, controller: this.tabsController }) {
        TabContent() { Column() {}.width('100%').height('100%') }
          .tabBar(this.mainTabItem($r('sys.symbol.house_fill'), '首页', 0))
        TabContent() { Column() {}.width('100%').height('100%') }
          .tabBar(this.mainTabItem($r('sys.symbol.folder_fill'), '文件', 1))
        TabContent() { Column() {}.width('100%').height('100%') }
          .tabBar(this.mainTabItem($r('sys.symbol.discover_fill'), '浏览', 2))
        TabContent() { Column() {}.width('100%').height('100%') }
          .tabBar(this.mainTabItem($r('sys.symbol.gearshape_fill'), '设置', 3))
      }
      .barOverlap(true)
      .barFloatingStyle({
        systemMaterial: Theme.barMaterial(),
        barSideMargin: 24,
        barBottomMargin: Math.max(this.bottomInsetVp, 28) + 8,
        maskColor: Color.Transparent
      })
      .scrollable(false)
      .animationDuration(0) // r821 空页签动画只增合成开销，内容可见性本就瞬切
      .onChange((index: number) => {
        if (index === this.lastSignalTabTarget) {
          this.lastSignalTabTarget = -1;
        } else {
          this.disarmReturnToBrowser();
        }
        if (index !== this.selectedTab) {
          const n: number = AppStorage.get<number>('multiSelectExitSignal') ?? 0;
          AppStorage.setOrCreate<number>('multiSelectExitSignal', n + 1);
        }
        if (index === 0 && index !== this.selectedTab) {
          this.bumpHomeSignal('homeShownTick');
        }
        this.markTabVisited(index);
        this.selectedTab = index;
        AppStorage.setOrCreate<boolean>('tabBarScrollHidden', false);
        this.syncTabBarVisibility();
      })
      .width('100%')
      .height(76 + Math.max(this.bottomInsetVp, 28))
      .translate({ y: this.tabBarHidden ? 150 : 0 })
      .opacity(this.tabBarHidden ? 0 : 1)
      .animation({ duration: 320, curve: Curve.EaseInOut })
      // r829：底栏带改 Default 吃掉整带触摸（照浏览器底栏口径）——r825 的
      // Transparent 不阻塞兄弟节点，priority 横向 Pan 又因 Tabs 本体不命中
      // 根本进不了手势竞技场，横滑仍穿透到下方 ListItem 的 swipeAction，
      // 任务卡跟着左滑露删除钮。Default 后底栏带（76+避让高）内触摸只归
      // 底栏，列表左滑/点按不再收到；带外列表照常滚动。FAB 底边距底
      // 104vp，正落在带顶之上，不被挡。隐藏态仍 None 不拦触摸。
      .hitTestBehavior(this.tabBarHidden ? HitTestMode.None : HitTestMode.Default)
      .priorityGesture(PanGesture({ fingers: 1, direction: PanDirection.Horizontal, distance: 8 }))
    }
    .width('100%').height('100%')
    .backgroundColor(this.themeTick >= 0 ? Theme.background() : Theme.background())
  }

  /**
   * r288 A6：目标页注册表。NavStore.push(名字, 参数) 压栈后，HdsNavigation 按名
   * 回调到这里构建对应的 HdsNavDestination。带原生标题栏的页面在这里给标题栏
   * （材质走 Theme.titleBarMaterialParams + 滚动模糊）；页眉是复合形态（自带
   * 工具栏/动态标题）的页面在这里 hideTitleBar，页眉保持页面内部原样。
   * r292：带标题栏的 10 页统一加 avoidLayoutSafeArea + enableComponentSafeArea
   * （HdsNavigationTitleBarOptions，两字段默认 false）——全屏窗口下目标页默认
   * expandSafeArea 顶到状态栏区，标题栏不避让就会与状态栏重叠（真机日志页实证）。
   * r293：原生标题没居中——HdsNavigationTitle 只有 mainTitle/subTitle，没有
   * 对齐选项，标题默认左对齐。10 页改走 TitleBarContentOptions.stackBuilder
   * （标题栏 stack 层构建器）：不再传 content.title（原生标题不渲染），stack
   * 层放 centeredBarTitle 的整宽居中 Text 当标题。
   */
  @Builder
  private destinationBuilder(name: string, param: Object) {
    if (name === 'Home') {
      // r366：四页签宿主成为栈底目标页，整簇页眉由它自己的标题栏托管——
      // r365 探针定案材质作用域只认 NavDestination 标题栏（根 Navigation
      // 标题栏 r364 真机不出材质）。标题行 / 分段与 r364 根栏形态、桥接
      // 完全一致（homeBarTitleRow / homeBarSegmentRow / AppStorage 桥未动），
      // 只是托管位置从根 .titleBar 换到本目标页的 .titleBar；栏材质与其它
      // 目标页同款（titleBarMaterialParams + COMMON_BLUR）。
      // r367 修复一（双页眉）：Home 目标页装着四个页签，切到文件/浏览/设置
      // 时本栏仍常驻、与各页自有页眉叠成双页眉（用户红圈报障）。改按
      // selectedTab 绑 hideTitleBar（仅首页页签显示本栏，与 r364 根
      // Navigation 时代同一绑定式）；隐藏时栏的布局预留一并撤掉，非首页
      // 页签回到其 r363 几何（页眉各自按 topInsetVp 避让状态栏）。
      // r405：文件页签也显示本栏——文件页自有页眉已整行删去、标题行搬入
      // 本栏由 stackBuilder 按页签分派到 filesBarTitleRow，不构成双页眉；
      // 浏览 / 设置仍隐藏，页眉各自按 topInsetVp 避让如旧。
      // r367 修复二（穿栏）：r366 的 .ignoreLayoutSafeArea(SYSTEM, TOP)
      // 真机未让内容钻到栏下（用户实证「还是没有透出来」），本版撤掉它，
      // 改走 icehomura safe-area 篇 §8.1 的真实工程配方：titleBar 的 style
      // 里 originalStyle 与 scrollEffectStyle 的 backgroundStyle.
      // backgroundColor 均设 Transparent（栏底不再是不透明背板，栏下内容
      // 才透得出来；材质走 systemMaterialEffect 不受影响），页面根再
      // expandSafeArea(SYSTEM, TOP)（见 homeTabsContent 尾注）。两式同属
      // TitleBarStyleOptions 的并列可选字段，与 scrollEffectOpts
      // COMMON_BLUR 无类型冲突，滚动模糊保留（其它目标页同款）。
      // 静止时首卡位置：r367 曾按「扩展使内容列上移一个栏高」在 HomeTab
      // 侧以 barSpaceVp() = topInsetVp + 100 补偿；r370 已整套撤除（补偿与
      // 两处 expandSafeArea 一并删除、几何实证见 homeTabsContent 尾注），
      // 静止几何回到 r366：栏预留区 + HomeTab 列顶 padding 8。
      // 返回：onBackPressed 与页级 onBackPress 共用 handleRootBack（多选 /
      // 设置子菜单的消费规则不变）。r373 更正：无可消费时不能返回 false——
      // “栈底目标页不被弹栈”的假设不成立，框架默认会把 Home 也弹掉、栈空
      // 后整屏空白（r372 真机实证）；改走 moveToBackgroundAtRoot 回桌面（r900），与改版前
      // 根内容顶层返回退出应用的语义一致。
      // r369 修复（栏下白板）：r367 起栏底已透明、栏材质半透，但真机标题栏
      // 区仍是一整片白板与灰页底断层（用户红圈报障）——白的不是栏，是本
      // 目标页的默认底色：内容帧自栏下起、栏后别无他物，透明栏透出的正是
      // 目标页默认白底。故给目标页本身刷 Theme.background()（页底灰/深色
      // #121212），栏区透出的即页色、整簇浮在页面上；HdsNavDestination 的
      // backgroundColor 走 CommonMethod 基类属性（openharmony common.d.ts），
      // 非 HDS 专有字段。表达式里读 themeTick（BrowserLite 同款式），切主题
      // 时随本页主题监听自增重算、即时跟色。仅 Home 分支刷，其它目标页不动。
      // r422：本栏改走系统渐变模糊（应用市场「探索」页同款，HGhubX 已真机
      // 验证的配方）：scrollEffectType 换 IMMERSIVE_GRADIENT_BLUR（静止
      // 全透明、滚动后标题栏自状态栏区域起渐变模糊，栏高 + maskExtraHeight
      // 默认 32vp 羽化）+ blurStrategy ENABLE + enableComponentSafeArea
      // false——内容不再预留栏的组件安全区、从 y=0 铺起从栏下穿过（此前
      // r367–r370「穿栏」未成的真因正是本字段为 true，与 expandSafeArea
      // 无关）；originalStyle / scrollEffectStyle 双透明随之撤除（渐变档
      // 用系统默认双态：静止透明、滚动材质模糊，强行指定底色会压住渐变
      // 过渡）。内容侧的栏高补偿改由各页签自理：首页列表内占位行（HomeTab
      // barSpacerH）、文件页体顶部占位（FileListView barTopInset）；浏览 /
      // 设置页签本栏隐藏、无预留可言，页眉仍各自按 topInsetVp 避让如旧。
      // 滚动联动靠目标页 bindToScrollable([TabScrollers 两实例])——官方
      // 推荐的绑定方式，嵌套在 HdsTabs 里的 List 也能被精确绑定。
      HdsNavDestination() {
        this.homeTabsContent()
      }.titleBar({
        avoidLayoutSafeArea: true,
        enableComponentSafeArea: false,
        style: {
          systemMaterialEffect: Theme.titleBarMaterialParams(),
          scrollEffectOpts: { enableScrollEffect: true, scrollEffectType: ScrollEffectType.IMMERSIVE_GRADIENT_BLUR },
          blurStrategy: BlurStrategy.ENABLE
        },
        content: {
          stackBuilder: () => { this.tabBarTitleRow(); }
        }
      })
      // r424：设置页签也显示本栏；r425 定版：本栏在设置页签下不承载任何
      // 内容（无标题无返回箭头，settingsBarTitleRow 空置，标题只留
      // Settings 页内一份、退子菜单走返回手势），显示只为滚动渐变模糊
      // 与栏面材质同其余页签一致；浏览仍隐藏
      // r486：浏览页签也显示本栏（四页签标题同款补齐，标题行走
      // browseBarTitleRow）——至此四页签下本栏恒显，hideTitleBar 恒
      // false。浏览内容是不滚动的 Column、无自有 Scroller，
      // homeBarScrollables 对页签 2 的回退绑定仍只是占位（栏的滚动
      // 渐变模糊在该页签不由内容触发，与隐藏时代无差）；起始页内容
      // 几何不动：⋯ 钮本就按 topInsetVp 避让落在标题带内，与新标题
      // 左右相对，详见 browseBarTitleRow 注
      .hideTitleBar(false)
      .hideBackButton(true)
      // r422：把页签的滚动容器绑给本目标页——标题栏的系统滚动效果
      // （渐变模糊）按 Scroller 的偏移同步（见上方 r422 注）。
      // r424：改按当前页签动态取（homeBarScrollables）——destinationBuilder
      // 随 selectedTab 重建、绑定随之切换，只绑当前页签的那一个
      .bindToScrollable(this.homeBarScrollables())
      .backgroundColor(this.themeTick >= 0 ? Theme.background() : Theme.background())
      .onBackPressed(() => {
        if (this.handleRootBack()) {
          return true;
        }
        // r373：本目标页被回调即说明它在栈顶、也就是栈底（其上无压栈页），
        // 无可消费时同页级兜底：回桌面，不让框架把 Home 弹栈留空白页、也不退出软件（r900）
        return this.moveToBackgroundAtRoot();
      })
      .onShown(() => {
        // r396：先消费待处理的跳首页信号——直读 AppStorage 而非 @Watch
        // （信号在 Home 被浏览器压栈页盖住时写入，@Watch 消费不可靠、
        // r395 真机未切页签，见 lastGoHomeSignal 字段注）。r468 起消费
        // 本体抽到 consumeGoHomeSignal，与栈底场景的 @Watch 消费共用、
        // 按水位去重；本处调用点与时机（Home 目标页每次 onShown 最先）
        // 不变。无待处理信号时整段跳过，不触发任何跳页签。
        this.consumeGoHomeSignal();
        // r379：Home 目标页重新可见（压栈页弹出回到栈底，如从日志页返回）→
        // 自增 'homeShownTick'，HomeTab 收到后重挂引擎监听并全量对齐。
        // 与 BrowserDestination 的 onShown → shownTick 同款桥；HomeTab 与本页
        // 同属一棵树、无包装层可传 @Prop，故走 AppStorage 计数。排在跳首页
        // 消费之后：HomeTab 的 shown 重同步（含分段请求补消费）在切页签
        // 发起之后跑。
        this.bumpHomeSignal('homeShownTick');
        // r451：从压栈页返回 → 滚动隐藏复位为显示（页面重现恒从显示态起步）
        AppStorage.setOrCreate<boolean>('tabBarScrollHidden', false);
        // r404：从压栈页返回 → 按当前页签与两页多选镜像校准页签栏显隐
        // （兜底点，理由见 syncTabBarVisibility 注）
        this.syncTabBarVisibility();
      })
      .onHidden(() => {
        // r394（追加）：Home 被压栈页盖住（跳首页落定后用户又点进了某个
        // 目标页）→ “回浏览器”武装作废：之后返回先回首页，再按返回应
        // 按平常退出应用，不再跳浏览页签
        // r469：作废走统一出口（连 ↓ 交接一并清，见 disarmReturnToBrowser）
        this.disarmReturnToBrowser();
      })
    } else if (name === 'About') {
      HdsNavDestination() {
        About()
      }.titleBar({
        avoidLayoutSafeArea: true,
        enableComponentSafeArea: false,
        style: {
          systemMaterialEffect: Theme.titleBarMaterialParams(),
          scrollEffectOpts: { enableScrollEffect: true, scrollEffectType: ScrollEffectType.IMMERSIVE_GRADIENT_BLUR },
          blurStrategy: BlurStrategy.ENABLE
        },
        content: { stackBuilder: () => { this.centeredBarTitle('关于'); } }
      })
      .hideBackButton(true) // r888 返回钮自绘在 centeredBarTitle 内，原生钮关掉防双钮
      // r423：与 Home（r422）同款——绑本页主滚动容器（PageScrollers），滚动时
      // 标题栏渐变模糊联动；目标页底色同 Home 表达式（读 themeTick 即时跟色）
      .bindToScrollable([PageScrollers.about])
      .backgroundColor(this.themeTick >= 0 ? Theme.background() : Theme.background())
    
      .transition(TransitionEffect.asymmetric(
        TransitionEffect.translate({ x: '100%' }).animation({ duration: 320, curve: Curve.EaseOut }),
        TransitionEffect.translate({ x: '100%' }).animation({ duration: 320, curve: Curve.EaseOut }))) // r860 返回滑出与进入对等
    } else if (name === 'Licenses') {
      HdsNavDestination() {
        Licenses()
      }.titleBar({
        avoidLayoutSafeArea: true,
        enableComponentSafeArea: false,
        style: {
          systemMaterialEffect: Theme.titleBarMaterialParams(),
          scrollEffectOpts: { enableScrollEffect: true, scrollEffectType: ScrollEffectType.IMMERSIVE_GRADIENT_BLUR },
          blurStrategy: BlurStrategy.ENABLE
        },
        content: { stackBuilder: () => { this.centeredBarTitle('开源许可'); } }
      })
      .hideBackButton(true) // r888 返回钮自绘在 centeredBarTitle 内，原生钮关掉防双钮
      // r465：与 About 同款——绑本页主滚动容器，标题栏渐变模糊随滚动联动
      .bindToScrollable([PageScrollers.licenses])
      .backgroundColor(this.themeTick >= 0 ? Theme.background() : Theme.background())
    } else if (name === 'Logs') {
      HdsNavDestination() {
        Logs()
      }.titleBar({
        avoidLayoutSafeArea: true,
        enableComponentSafeArea: false,
        style: {
          systemMaterialEffect: Theme.titleBarMaterialParams(),
          scrollEffectOpts: { enableScrollEffect: true, scrollEffectType: ScrollEffectType.IMMERSIVE_GRADIENT_BLUR },
          blurStrategy: BlurStrategy.ENABLE
        },
        content: { stackBuilder: () => { this.centeredBarTitle('运行日志'); } }
      })
      .hideBackButton(true) // r888 返回钮自绘在 centeredBarTitle 内，原生钮关掉防双钮
      // r423：与 Home（r422）同款——绑本页主滚动容器（PageScrollers），滚动时
      // 标题栏渐变模糊联动；目标页底色同 Home 表达式（读 themeTick 即时跟色）
      .bindToScrollable([PageScrollers.logs])
      .backgroundColor(this.themeTick >= 0 ? Theme.background() : Theme.background())
    
      .transition(TransitionEffect.asymmetric(
        TransitionEffect.translate({ x: '100%' }).animation({ duration: 320, curve: Curve.EaseOut }),
        TransitionEffect.translate({ x: '100%' }).animation({ duration: 320, curve: Curve.EaseOut }))) // r860 返回滑出与进入对等
    } else if (name === 'Shortcuts') {
      HdsNavDestination() {
        Shortcuts()
      }.titleBar({
        avoidLayoutSafeArea: true,
        enableComponentSafeArea: false,
        style: {
          systemMaterialEffect: Theme.titleBarMaterialParams(),
          scrollEffectOpts: { enableScrollEffect: true, scrollEffectType: ScrollEffectType.IMMERSIVE_GRADIENT_BLUR },
          blurStrategy: BlurStrategy.ENABLE
        },
        content: { stackBuilder: () => { this.centeredBarTitle('快捷方式'); } }
      })
      .hideBackButton(true) // r888 返回钮自绘在 centeredBarTitle 内，原生钮关掉防双钮
      // r423：与 Home（r422）同款——绑本页主滚动容器（PageScrollers），滚动时
      // 标题栏渐变模糊联动；目标页底色同 Home 表达式（读 themeTick 即时跟色）
      .bindToScrollable([PageScrollers.shortcuts])
      .backgroundColor(this.themeTick >= 0 ? Theme.background() : Theme.background())
    } else if (name === 'ThemePreview') {
      HdsNavDestination() {
        ThemePreview({ navThemeUrl: (param as Record<string, string> | undefined)?.themeUrl ?? '' })
      }.titleBar({
        avoidLayoutSafeArea: true,
        enableComponentSafeArea: false,
        style: {
          systemMaterialEffect: Theme.titleBarMaterialParams(),
          scrollEffectOpts: { enableScrollEffect: true, scrollEffectType: ScrollEffectType.IMMERSIVE_GRADIENT_BLUR },
          blurStrategy: BlurStrategy.ENABLE
        },
        content: { stackBuilder: () => { this.centeredBarTitle('主题预览'); } }
      })
      .hideBackButton(true) // r888 返回钮自绘在 centeredBarTitle 内，原生钮关掉防双钮
      // r423：与 Home（r422）同款——绑本页主滚动容器（PageScrollers），滚动时
      // 标题栏渐变模糊联动；目标页底色同 Home 表达式（读 themeTick 即时跟色）
      .bindToScrollable([PageScrollers.themePreview])
      .backgroundColor(this.themeTick >= 0 ? Theme.background() : Theme.background())
    } else if (name === 'Aria2Settings') {
      HdsNavDestination() {
        Aria2Settings()
      }.titleBar({
        avoidLayoutSafeArea: true,
        enableComponentSafeArea: false,
        style: {
          systemMaterialEffect: Theme.titleBarMaterialParams(),
          scrollEffectOpts: { enableScrollEffect: true, scrollEffectType: ScrollEffectType.IMMERSIVE_GRADIENT_BLUR },
          blurStrategy: BlurStrategy.ENABLE
        },
        content: { stackBuilder: () => { this.centeredBarTitle('Aria2 设置'); } }
      })
      .hideBackButton(true) // r888 返回钮自绘在 centeredBarTitle 内，原生钮关掉防双钮
      // r423：与 Home（r422）同款——绑本页主滚动容器（PageScrollers），滚动时
      // 标题栏渐变模糊联动；目标页底色同 Home 表达式（读 themeTick 即时跟色）
      .bindToScrollable([PageScrollers.aria2Settings])
      .backgroundColor(this.themeTick >= 0 ? Theme.background() : Theme.background())
    
      .transition(TransitionEffect.asymmetric(
        TransitionEffect.translate({ x: '100%' }).animation({ duration: 320, curve: Curve.EaseOut }),
        TransitionEffect.translate({ x: '100%' }).animation({ duration: 320, curve: Curve.EaseOut }))) // r860 返回滑出与进入对等
    } else if (name === 'TaskDetails') {
      // 页眉带状态操作按钮（暂停/打开/删除等），是复合形态：隐藏原生标题栏，页眉保持原样
      HdsNavDestination() {
        Stack({ alignContent: Alignment.TopStart }) {
          TaskDetails({ taskIdParam: (param as Record<string, string> | undefined)?.taskId ?? '' })
          this.backButtonOverlay()
        }.width('100%').height('100%')
      }.hideTitleBar(true)
      .backgroundColor(this.themeTick >= 0 ? Theme.background() : Theme.background())
    } else if (name === 'History') {
      // 页眉带多选/清空按钮（复合形态）：同上
      HdsNavDestination() {
        Stack({ alignContent: Alignment.TopStart }) {
          History()
          this.backButtonOverlay()
        }.width('100%').height('100%')
      }.hideTitleBar(true)
      .backgroundColor(this.themeTick >= 0 ? Theme.background() : Theme.background())
    } else if (name === 'FileDetails') {
      // 页眉带删除/多选按钮（复合形态）：同上；宿主只用 filter 参数（fileName 旧版也没用）
      // r291：多选开着时按返回先退出多选、不直接弹页——与下方 Settings 目标页同一条
      // 规则（读 AppStorage 标志、发退出信号、消费手势），退出动作由 FileDetails 执行
      HdsNavDestination() {
        Stack({ alignContent: Alignment.TopStart }) {
          FileDetails({ filterParam: (param as Record<string, string> | undefined)?.filter ?? '' })
          this.backButtonOverlay()
        }.width('100%').height('100%')
      }.hideTitleBar(true)
      .backgroundColor(this.themeTick >= 0 ? Theme.background() : Theme.background())
      .onBackPressed(() => {
        const ms: boolean = AppStorage.get<boolean>('fileDetailsMultiSelect') ?? false;
        if (ms) {
          const n: number = AppStorage.get<number>('fileDetailsMultiExit') ?? 0;
          AppStorage.setOrCreate<number>('fileDetailsMultiExit', n + 1);
          return true;
        }
        return false;
      })
    } else if (name === 'BrowserLite') {
      // 浏览器自带完整 chrome：包装组件桥接 onShown/onBackPressed（见文件末尾）
      BrowserDestination({
        navUrl: (param as Record<string, string> | undefined)?.url ?? '',
        navIncognito: (param as Record<string, string> | undefined)?.incognito ?? '',
        navBookmarklet: (param as Record<string, string> | undefined)?.bookmarklet ?? '',
        navScrollY: (param as Record<string, string> | undefined)?.scrollY ?? '',
        navChain: (param as Record<string, string> | undefined)?.chain ?? ''
      })
    } else if (name === 'Bookmarks') {
      // 页眉带导出/导入按钮（复合形态）：隐藏原生标题栏，页眉保持原样
      HdsNavDestination() {
        Stack({ alignContent: Alignment.TopStart }) {
          Bookmarks()
          this.backButtonOverlay()
        }.width('100%').height('100%')
      }.hideTitleBar(true)
      .backgroundColor(this.themeTick >= 0 ? Theme.background() : Theme.background())
    } else if (name === 'CapturedLinks') {
      // 页眉带全部下载/清空按钮（复合形态）：同上
      HdsNavDestination() {
        Stack({ alignContent: Alignment.TopStart }) {
          CapturedLinks()
          this.backButtonOverlay()
        }.width('100%').height('100%')
      }.hideTitleBar(true)
      .backgroundColor(this.themeTick >= 0 ? Theme.background() : Theme.background())
    } else if (name === 'DriveBrowser') {
      HdsNavDestination() {
        DriveBrowser()
      }.titleBar({
        avoidLayoutSafeArea: true,
        enableComponentSafeArea: false,
        style: {
          systemMaterialEffect: Theme.titleBarMaterialParams(),
          scrollEffectOpts: { enableScrollEffect: true, scrollEffectType: ScrollEffectType.IMMERSIVE_GRADIENT_BLUR },
          blurStrategy: BlurStrategy.ENABLE
        },
        content: { stackBuilder: () => { this.centeredBarTitle('Google Drive'); } }
      })
      .hideBackButton(true) // r888 返回钮自绘在 centeredBarTitle 内，原生钮关掉防双钮
      // r423：与 Home（r422）同款——绑本页主滚动容器（PageScrollers），滚动时
      // 标题栏渐变模糊联动；目标页底色同 Home 表达式（读 themeTick 即时跟色）
      .bindToScrollable([PageScrollers.driveBrowser])
      .backgroundColor(this.themeTick >= 0 ? Theme.background() : Theme.background())
    
      .transition(TransitionEffect.asymmetric(
        TransitionEffect.translate({ x: '100%' }).animation({ duration: 320, curve: Curve.EaseOut }),
        TransitionEffect.translate({ x: '100%' }).animation({ duration: 320, curve: Curve.EaseOut }))) // r860 返回滑出与进入对等
    } else if (name === 'ManualFilters') {
      // 页眉带多选按钮（复合形态）：隐藏原生标题栏，页眉保持原样
      HdsNavDestination() {
        Stack({ alignContent: Alignment.TopStart }) {
          ManualFilters()
          this.backButtonOverlay()
        }.width('100%').height('100%')
      }.hideTitleBar(true)
      .backgroundColor(this.themeTick >= 0 ? Theme.background() : Theme.background())
    
      .transition(TransitionEffect.asymmetric(
        TransitionEffect.translate({ x: '100%' }).animation({ duration: 320, curve: Curve.EaseOut }),
        TransitionEffect.translate({ x: '100%' }).animation({ duration: 320, curve: Curve.EaseOut }))) // r860 返回滑出与进入对等
    } else if (name === 'Passwords') {
      HdsNavDestination() {
        Passwords()
      }.titleBar({
        avoidLayoutSafeArea: true,
        enableComponentSafeArea: false,
        style: {
          systemMaterialEffect: Theme.titleBarMaterialParams(),
          scrollEffectOpts: { enableScrollEffect: true, scrollEffectType: ScrollEffectType.IMMERSIVE_GRADIENT_BLUR },
          blurStrategy: BlurStrategy.ENABLE
        },
        content: { stackBuilder: () => { this.centeredBarTitle('密码管理'); } }
      })
      .hideBackButton(true) // r888 返回钮自绘在 centeredBarTitle 内，原生钮关掉防双钮
      // r423：与 Home（r422）同款——绑本页主滚动容器（PageScrollers），滚动时
      // 标题栏渐变模糊联动；目标页底色同 Home 表达式（读 themeTick 即时跟色）
      .bindToScrollable([PageScrollers.passwords])
      .backgroundColor(this.themeTick >= 0 ? Theme.background() : Theme.background())
    
      .transition(TransitionEffect.asymmetric(
        TransitionEffect.translate({ x: '100%' }).animation({ duration: 320, curve: Curve.EaseOut }),
        TransitionEffect.translate({ x: '100%' }).animation({ duration: 320, curve: Curve.EaseOut }))) // r860 返回滑出与进入对等
    } else if (name === 'SchedulerPage') {
      HdsNavDestination() {
        SchedulerPage()
      }.titleBar({
        avoidLayoutSafeArea: true,
        enableComponentSafeArea: false,
        style: {
          systemMaterialEffect: Theme.titleBarMaterialParams(),
          scrollEffectOpts: { enableScrollEffect: true, scrollEffectType: ScrollEffectType.IMMERSIVE_GRADIENT_BLUR },
          blurStrategy: BlurStrategy.ENABLE
        },
        content: { stackBuilder: () => { this.centeredBarTitle('定时下载'); } }
      })
      .hideBackButton(true) // r888 返回钮自绘在 centeredBarTitle 内，原生钮关掉防双钮
      // r423：与 Home（r422）同款——绑本页主滚动容器（PageScrollers），滚动时
      // 标题栏渐变模糊联动；目标页底色同 Home 表达式（读 themeTick 即时跟色）
      .bindToScrollable([PageScrollers.scheduler])
      .backgroundColor(this.themeTick >= 0 ? Theme.background() : Theme.background())
    
      .transition(TransitionEffect.asymmetric(
        TransitionEffect.translate({ x: '100%' }).animation({ duration: 320, curve: Curve.EaseOut }),
        TransitionEffect.translate({ x: '100%' }).animation({ duration: 320, curve: Curve.EaseOut }))) // r860 返回滑出与进入对等
    } else if (name === 'SiteSettingsList') {
      HdsNavDestination() {
        SiteSettingsList()
      }.titleBar({
        avoidLayoutSafeArea: true,
        enableComponentSafeArea: false,
        style: {
          systemMaterialEffect: Theme.titleBarMaterialParams(),
          scrollEffectOpts: { enableScrollEffect: true, scrollEffectType: ScrollEffectType.IMMERSIVE_GRADIENT_BLUR },
          blurStrategy: BlurStrategy.ENABLE
        },
        content: { stackBuilder: () => { this.centeredBarTitle('按站点设置'); } }
      })
      .hideBackButton(true) // r888 返回钮自绘在 centeredBarTitle 内，原生钮关掉防双钮
      // r423：与 Home（r422）同款——绑本页主滚动容器（PageScrollers），滚动时
      // 标题栏渐变模糊联动；目标页底色同 Home 表达式（读 themeTick 即时跟色）
      .bindToScrollable([PageScrollers.siteSettings])
      .backgroundColor(this.themeTick >= 0 ? Theme.background() : Theme.background())
    
      .transition(TransitionEffect.asymmetric(
        TransitionEffect.translate({ x: '100%' }).animation({ duration: 320, curve: Curve.EaseOut }),
        TransitionEffect.translate({ x: '100%' }).animation({ duration: 320, curve: Curve.EaseOut }))) // r860 返回滑出与进入对等
    } else if (name === 'UrlAppMapping') {
      HdsNavDestination() {
        UrlAppMappingPage()
      }.titleBar({
        avoidLayoutSafeArea: true,
        enableComponentSafeArea: false,
        style: {
          systemMaterialEffect: Theme.titleBarMaterialParams(),
          scrollEffectOpts: { enableScrollEffect: true, scrollEffectType: ScrollEffectType.IMMERSIVE_GRADIENT_BLUR },
          blurStrategy: BlurStrategy.ENABLE
        },
        content: { stackBuilder: () => { this.centeredBarTitle('域名→App 映射'); } }
      })
      .hideBackButton(true) // r888 返回钮自绘在 centeredBarTitle 内，原生钮关掉防双钮
      // r423：与 Home（r422）同款——绑本页主滚动容器（PageScrollers），滚动时
      // 标题栏渐变模糊联动；目标页底色同 Home 表达式（读 themeTick 即时跟色）
      .bindToScrollable([PageScrollers.urlAppMapping])
      .backgroundColor(this.themeTick >= 0 ? Theme.background() : Theme.background())
    
      .transition(TransitionEffect.asymmetric(
        TransitionEffect.translate({ x: '100%' }).animation({ duration: 320, curve: Curve.EaseOut }),
        TransitionEffect.translate({ x: '100%' }).animation({ duration: 320, curve: Curve.EaseOut }))) // r860 返回滑出与进入对等
    } else if (name === 'TextViewer') {
      // 页眉是文件名+另存为（复合形态）：隐藏原生标题栏，页眉保持原样
      HdsNavDestination() {
        Stack({ alignContent: Alignment.TopStart }) {
          TextViewer({ filePathParam: (param as Record<string, string> | undefined)?.filePath ?? '' })
          this.backButtonOverlay()
        }.width('100%').height('100%')
      }.hideTitleBar(true)
      .backgroundColor(this.themeTick >= 0 ? Theme.background() : Theme.background())
    } else if (name === 'VideoPlayer') {
      // r295：内置播放器自带完整 chrome（黑色沉浸页）：隐藏原生标题栏。
      // 全屏时按返回先退全屏、不直接弹页——与上方 FileDetails 目标页同一条规则
      // （读 AppStorage 标志、发退出信号、消费手势），退出动作由 VideoPlayer 执行
      HdsNavDestination() {
        VideoPlayer({
          filePathParam: (param as Record<string, string> | undefined)?.filePath ?? '',
          fileNameParam: (param as Record<string, string> | undefined)?.fileName ?? ''
        })
      }.hideTitleBar(true)
      .backgroundColor(Color.Black)
      .onBackPressed(() => {
        // r751：播放器关闭流程进行中（closePlayer 已置标志、正在退栈）时
        // 消费返回，防双重退栈把下层页面也弹掉
        if (AppStorage.get<boolean>('videoPlayerClosing') ?? false) {
          return true;
        }
        const fs: boolean = AppStorage.get<boolean>('videoPlayerFullscreen') ?? false;
        if (fs) {
          const n: number = AppStorage.get<number>('videoPlayerExitFs') ?? 0;
          AppStorage.setOrCreate<number>('videoPlayerExitFs', n + 1);
          return true;
        }
        return false;
      })
    } else if (name === 'ImageViewer') {
      // r344：内置图片查看器自带顶栏（黑色沉浸页）：隐藏原生标题栏。
      // 无全屏/横屏状态，返回手势走默认弹页，不需 onBackPressed 接管（与 VideoPlayer 的差别）
      HdsNavDestination() {
        ImageViewer({
          filePathParam: (param as Record<string, string> | undefined)?.filePath ?? '',
          fileNameParam: (param as Record<string, string> | undefined)?.fileName ?? ''
        })
      }.hideTitleBar(true)
      .backgroundColor(Color.Black)
    } else if (name === 'AudioPlayer') {
      // r751：内置音频播放器自带顶栏（沉浸页）：隐藏原生标题栏
      HdsNavDestination() {
        AudioPlayer({
          filePathParam: (param as Record<string, string> | undefined)?.filePath ?? '',
          fileNameParam: (param as Record<string, string> | undefined)?.fileName ?? ''
        })
      }.hideTitleBar(true)
      .backgroundColor(Color.Black)
    } else if (name === 'FolderView') {
      // r751：app 内目录页（文件定位回退），自带页眉：隐藏原生标题栏
      HdsNavDestination() {
        Stack({ alignContent: Alignment.TopStart }) {
          FolderView({
          dirPathParam: (param as Record<string, string> | undefined)?.dirPath ?? '',
          targetPathParam: (param as Record<string, string> | undefined)?.targetPath ?? '',
          dirLabelParam: (param as Record<string, string> | undefined)?.dirLabel ?? ''
        })
          this.backButtonOverlay()
        }.width('100%').height('100%')
      }.hideTitleBar(true)
      .backgroundColor(this.themeTick >= 0 ? Theme.background() : Theme.background())
    } else if (name === 'SettingsDownload') {
      // r863 设置子页统一压栈（与定时/映射等 9 页同 transition/无底栏）
      HdsNavDestination() {
        Stack({ alignContent: Alignment.TopStart }) {
          Settings({ fixedSubMenu: 'download' })
          this.backButtonOverlay()
        }.width('100%').height('100%')
      }.hideTitleBar(true)
      .backgroundColor(this.themeTick >= 0 ? Theme.background() : Theme.background())
      .transition(TransitionEffect.asymmetric(
        TransitionEffect.translate({ x: '100%' }).animation({ duration: 320, curve: Curve.EaseOut }),
        TransitionEffect.translate({ x: '100%' }).animation({ duration: 320, curve: Curve.EaseOut })))
    } else if (name === 'SettingsBrowser') {
      // r863 设置子页统一压栈（与定时/映射等 9 页同 transition/无底栏）
      HdsNavDestination() {
        Stack({ alignContent: Alignment.TopStart }) {
          Settings({ fixedSubMenu: 'browser' })
          this.backButtonOverlay()
        }.width('100%').height('100%')
      }.hideTitleBar(true)
      .backgroundColor(this.themeTick >= 0 ? Theme.background() : Theme.background())
      .transition(TransitionEffect.asymmetric(
        TransitionEffect.translate({ x: '100%' }).animation({ duration: 320, curve: Curve.EaseOut }),
        TransitionEffect.translate({ x: '100%' }).animation({ duration: 320, curve: Curve.EaseOut })))
    } else if (name === 'SettingsEngine') {
      // r863 设置子页统一压栈（与定时/映射等 9 页同 transition/无底栏）
      HdsNavDestination() {
        Stack({ alignContent: Alignment.TopStart }) {
          Settings({ fixedSubMenu: 'engine' })
          this.backButtonOverlay()
        }.width('100%').height('100%')
      }.hideTitleBar(true)
      .backgroundColor(this.themeTick >= 0 ? Theme.background() : Theme.background())
      .transition(TransitionEffect.asymmetric(
        TransitionEffect.translate({ x: '100%' }).animation({ duration: 320, curve: Curve.EaseOut }),
        TransitionEffect.translate({ x: '100%' }).animation({ duration: 320, curve: Curve.EaseOut })))
    } else if (name === 'SettingsLanguage') {
      // r863 设置子页统一压栈（与定时/映射等 9 页同 transition/无底栏）
      HdsNavDestination() {
        Stack({ alignContent: Alignment.TopStart }) {
          Settings({ fixedSubMenu: 'language' })
          this.backButtonOverlay()
        }.width('100%').height('100%')
      }.hideTitleBar(true)
      .backgroundColor(this.themeTick >= 0 ? Theme.background() : Theme.background())
      .transition(TransitionEffect.asymmetric(
        TransitionEffect.translate({ x: '100%' }).animation({ duration: 320, curve: Curve.EaseOut }),
        TransitionEffect.translate({ x: '100%' }).animation({ duration: 320, curve: Curve.EaseOut })))
    } else if (name === 'SettingsAppearance') {
      // r863 设置子页统一压栈（与定时/映射等 9 页同 transition/无底栏）
      HdsNavDestination() {
        Stack({ alignContent: Alignment.TopStart }) {
          Settings({ fixedSubMenu: 'appearance' })
          this.backButtonOverlay()
        }.width('100%').height('100%')
      }.hideTitleBar(true)
      .backgroundColor(this.themeTick >= 0 ? Theme.background() : Theme.background())
      .transition(TransitionEffect.asymmetric(
        TransitionEffect.translate({ x: '100%' }).animation({ duration: 320, curve: Curve.EaseOut }),
        TransitionEffect.translate({ x: '100%' }).animation({ duration: 320, curve: Curve.EaseOut })))
    } else if (name === 'Settings') {
      // 设置页自带动态页眉（标题随子菜单变、子菜单有页内返回箭头）：隐藏原生标题栏。
      // 子菜单开着时按返回先关子菜单、不直接弹页——与页签形态下 MainTabs.onBackPress
      // 和旧版 Settings 独立页 onBackPress 同一条规则，这里在目标页层接管
      HdsNavDestination() {
        Stack({ alignContent: Alignment.TopStart }) {
          Settings()
          this.backButtonOverlay()
        }.width('100%').height('100%')
      }.hideTitleBar(true)
      .backgroundColor(this.themeTick >= 0 ? Theme.background() : Theme.background())
      .onBackPressed(() => {
        const sub: string = AppStorage.get<string>('settingsSubMenu') ?? '';
        if (sub.length > 0) {
          AppStorage.setOrCreate<string>('settingsSubMenu', '');
          return true;
        }
        return false;
      })
    }
  }

  build() {
    // r518：根层 Stack 最下层挂旁听专用常驻宿主 Web（SniffHostWeb）——不随
    // BrowserLite 目标页压栈/弹出销毁，旁听会话的播放器活在它里面，用户
    // 回首页/切页签时不死。隐藏手法（366x400 真尺寸 + opacity 0 +
    // HitTestMode.None）在组件内，与 NavWebFetcher 取流 Web 同款。
    Stack() {
      if (this.hostMounted) {
        SniffHostWeb()
      }
      // r288 A6：HdsNavigation 宿主（栈模式），打开的页面都是 HdsNavDestination。
      // r366：四页签宿主本身是栈底目标页 'Home'（NavStore 初始路径，内容见
      // destinationBuilder 的 Home 分支与 homeTabsContent），根内容只剩占位
      // （栈底目标页恒在，正常流程永不露出）；根标题栏恒隐藏——首页栏由
      // Home 目标页自己的标题栏承担（材质作用域只认 NavDestination 标题栏，
      // r365 定案），压栈目标页各自带栏 / 隐藏栏接管，恒单栏。
      HdsNavigation(NavStore.stack) {
        Column()
          .width('100%')
          .height('100%')
          .backgroundColor(Theme.background())
      }
      .mode(NavigationMode.Stack)
      .hideTitleBar(true)
      .hideBackButton(true)
      .navDestination(this.destinationBuilder)
      .width('100%').height('100%')
    }
    .width('100%')
    .height('100%')
  }
}

/**
 * r288 A6：浏览器目标页的包装组件。BrowserLite 自带完整 chrome（隐藏原生标题栏），
 * 包装层把导航生命周期桥回组件（组件本体逻辑一字未动）：
 * - onShown → shownTick 递增，BrowserLite 的 @Watch 收到后走原 onPageShow 的回页刷新
 *   （文字大小/快捷条/DoH/化妆品过滤/UA/状态栏在从设置等页回来时重新应用）；
 * - onBackPressed → BrowserLite 在 aboutToAppear 里经 backHandlerSink 回注的
 *   onBackPress 闭包（先关弹窗 → 网页原生历史 → 自维护标签历史 → 都没有才弹页）。
 */
@Component
struct BrowserDestination {
  @Prop navUrl: string = '';
  @Prop navIncognito: string = '';
  @Prop navBookmarklet: string = '';
  /** r469：↓ 回程重开时要恢复的滚动位置（vp），透传给 BrowserLite */
  @Prop navScrollY: string = '';
  /** r471：↓ 回程重开时要带回的网页内历史链（JSON 串），透传给 BrowserLite */
  @Prop navChain: string = '';
  @State shownTick: number = 0;
  private backHandler: (() => boolean) | null = null;

  /** r523：目标页销毁（被弹出）时同步灭掉「浏览器页在场」信号（与 onHidden
   * 双保险，喂给 WebViewFetcher 的场景分流，见 onShown 处注释）。 */
  aboutToDisappear(): void {
    WebViewFetcher.setBrowserPagePresent(false);
  }

  build() {
    HdsNavDestination() {
      BrowserLite({
        navUrl: this.navUrl,
        navIncognito: this.navIncognito,
        navBookmarklet: this.navBookmarklet,
        navScrollY: this.navScrollY,
        navChain: this.navChain,
        shownTick: this.shownTick,
        backHandlerSink: (handler: () => boolean) => {
          this.backHandler = handler;
        }
      })
    }
    .hideTitleBar(true)
    .backgroundColor(Theme.background())
    .onShown(() => {
      // r523：同步点亮「浏览器页在场」信号——HlsDownloader 的清单独链
      // 场景分流先看它再看探针（页面刚被弹出时探针会回阳性，见
      // WebViewFetcher 的 r523 注释）。
      WebViewFetcher.setBrowserPagePresent(true);
      this.shownTick++;
    })
    .onHidden(() => {
      // r523：目标页被盖住/被弹出即灭信号（与 aboutToDisappear 双保险）。
      WebViewFetcher.setBrowserPagePresent(false);
    })
    .onBackPressed(() => {
      if (this.backHandler) {
        return this.backHandler();
      }
      return false;
    })
  }
}
