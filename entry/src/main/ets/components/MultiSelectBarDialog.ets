/**
 * 多选操作条（首页 / 文件页共用一个组件，靠 page 参数分桥）。
 * 历史：r406 弹窗承载 → r407/r409 材质几经反复 → r410 迷你栏 → r417 页内
 * 直挂自绘磨砂玻璃胶囊（壳 306×58、计数区 64、三钮 48、间隙 24、两端
 * 内距 12）→ r419 胶囊表面换 backgroundEffect 玻璃配方。
 * r433（本版）：渲染换华为工单 D657224 官方 demo 的形态——HdsTabs 纯作
 * 悬浮工具栏宿主（一个空 TabContent + 自定义 tabBar + barOverlap +
 * barFloatingStyle{ barWidth / barBottomMargin / gradientMask /
 * systemMaterialEffect }），胶囊本体由系统材质绘制，与主底栏同源；自绘
 * 玻璃壳（backgroundEffect + 描边 + 圆角）整段删除。内容（计数 + 分享 /
 * 保存 / 删除三钮）、几何（小屏宽 306、高 58、计数区 64、钮 48、间隙
 * 24、内距 12）、禁用逻辑、AppStorage 桥（计数读键、动作先写名后自增
 * 信号键）与 r419 逐项一致，只换渲染层。
 * 材质参数走 Theme.hdsBarMaterialParams()（与主底栏同一个助手：类型
 * ADAPTIVE、档位跟设置里的沉浸光感厚度），不写死 demo 的 ADAPTIVE 档位。
 * gradientMask：maskColor = Theme.gradientMaskColor()（页底 @40%），
 * maskHeight 92（demo 值）。
 * 宿主几何：HdsTabs 本体宽 306、高 = 58 + bottomMargin（页面传入，与旧
 * 胶囊宿主的 padding-bottom 同值同式），barBottomMargin = bottomMargin，
 * 停在根 Stack 底部——覆盖面只有胶囊本体 + 其正下方 306 宽的距底带
 * （该带正对列表多选时预留的底部留白区，无行内容需要交互），页面其余
 * 区域（含胶囊左右）不被遮挡，列表照常滚动 / 点选。
 * 弹窗回退路径（HomeTab / FileListView 的 openMsBarDialog，r410 起休眠）
 * 继续经 buildMsBarContent 承载，内容改渲染本宿主（bottomMargin=0，盒子
 * 偏移仍由弹窗 offset 承担）——全仓只有这一份操作条实现，无双份内容。
 * r434：① HdsTabs 宿主层抽成共用组件 MaterialBarHost（本组件与
 * TaskDialogs 的弹窗底部动作栏共用），本组件只留内容（计数 + 三钮）与
 * 桥；② 三钮按 demo 口径改透明底——r433 真机上旧实心填充（浅 #E9E9EB /
 * 深 #262629）在真材质胶囊上读成扁平灰盘（用户：「按钮有问题」），
 * demo 里栏上按钮一律透明、材质从钮底透出，本版照此去掉填充，几何 /
 * 字形 / 配色 / 禁用逻辑不变。
 * r435（崩溃假设修复）：r434 真机点「多选」进多选即崩（系统 APP_CRASH，
 * 应用日志无堆栈）。r433 自含宿主真机正常；r434 在多选路径上的结构增
 * 量只有宿主层抽成 MaterialBarHost——内容改经跨组件 @BuilderParam 传
 * 入、宿主多一层组件嵌套与第二份主题监听、几何改参数化（宽走条件表
 * 达式、高由独立参数拼）。本版按调试消元法只撤这一步：MultiSelectBarHost
 * 恢复 r433 自含形态（HdsTabs 宿主层内嵌本组件、tabBar 用本组件自己的
 * msBarContent、宽固定 306、高 58 + bottomMargin、悬浮样式主题重算用
 * 本组件自己的 themeTick），不再经 MaterialBarHost；对外接口（page /
 * bottomMargin、buildMsBarContent）与 r434 逐字不变，调用方零改动；
 * r434 的三钮透明底保留。弹窗动作栏仍走 MaterialBarHost（弹窗路径真
 * 机可开可渲染，不在本假设范围内）。本修复为假设，真机验证前不定案。
 * r437（多选条两修）：① 三钮按用户意见改中道样式——controlBorder
 * 描边 + systemMaterial + glass() 轻底 + BlurStyle.Thin（标题栏圆钮
 * 配方），不再是无边框的裸字形，也不回实心灰盘；② 内容偏下修正——
 * 截图像素实测胶囊中心比内容盒中心高约 5.1vp，msBarContent 的 Row
 * 加 bottom 内距 10 把内容中心上移对齐胶囊中心，宿主几何不动。
 * r438：横向居中补偿——实测 HdsTabs 给自定义 tabBar 内容加 +12 前导
 * 内嵌（内容整列右移约 12vp），msBarContent 的 Row 左内距 12→0 抵
 * 消，内容列回胶囊内左右对称。另注：胶囊下方那条软灰带经像素剖面
 * 定案为 HDS 悬浮栏自带的下向投影（紧贴胶囊底最深、向下约 18vp 渐
 * 隐，胶囊上方与两侧中高处无带），HdsTabsFloatingStyle 与
 * HdsTabsAttribute 里都没有阴影开关，SDK 层无解，不在本版处理。
 * r439 真机后用户拍板「沉浸光感材质保留」：退回自绘玻璃胶囊的方案
 * 取消、材质宿主保留。用户同时澄清：灰带问题不在钮形（钮保持 r439
 * 配方、本版不动），而在胶囊下方那块灰，并指出主底栏（同为 HdsTabs
 * 悬浮材质栏）就没有这块。r440（本版）只处理这块灰：两栏逐字段对
 * 照，材质参数逐字相同（同走 Theme.hdsBarMaterialParams），差异在
 * 宿主几何——主栏宿主全屏、胶囊靠 barSideMargin 24 悬在整屏里，投
 * 影四周有羽化余地；本宿主被压成与胶囊同宽（306）的窄带，投影横向
 * 零余地、被宿主边界齐边裁断（r438 像素剖面：灰带上缘宽 304≈宿主
 * 宽、侧缘近垂直），才读成一块硬边灰板。修法：宿主宽 306→346，悬
 * 浮样式改照主栏口径以 barSideMargin 20 定胶囊位（306 = 346 −
 * 2×20、居中不变），投影左右各得 20vp 羽化空间；胶囊尺寸/位置/
 * 距底、内容、桥全不动。gradientMask 不跟：它管栏后内容羽化、非
 * 投影，且在本窄带宿主上 r436 已因读成平灰矩形撤除过，不回头。
 * r441（本版）：r440 真机证伪——统一胶囊消失，计数区独占一只小胶
 * 囊、三钮散成独立浅圆、分享钮半出右缘、删除钮出屏，内容铺展超
 * 出整屏宽。即：撤掉 barWidth 改 barSideMargin 后，自定义 tabBar
 * 内容的排布基准不再是胶囊宽（306），而是随无钉死的栏几何放大；
 * 「全宽宿主 + barSideMargin 30」与 r440 只差宿主宽与边距值、机
 * 制相同，一并否决（MainTabs 的 barSideMargin 成立靠的是框架原
 * 生 BottomTabBarStyle 页签项、框架全权排版，不能类推到自定义
 * @Builder 内容行）。本版两件事：① 几何精确恢复 r439——宿主宽
 * 回 306、floatingStyle 回 barWidth{306/400/500} 钉死（断点按本
 * 体宽选、恒走小档 306）；② 三钮按用户「按钮不是圆的」改确定性
 * 圆形构造——撤 Button，改 48×48 Stack + borderRadius 24 +
 * clip(true)，描边与 glass 轻底 + BlurStyle.Thin 照旧，撤
 * systemMaterial（钮坐在材质栏上不需要自带材质；且 Button 的材
 * 质/模糊底板按自身圆角几何绘制、不跟 borderRadius 24，是方片
 * 轮廓的头号嫌疑），点按改容器 onClick + 选中数门控（0 选时不
 * 触发、opacity 0.35 照旧）。投影问题随几何恢复回到 r439 状态
 * （硬边灰带仍在），待另案处理。
 * r442（本版）：用户定案——多选弹出的这个栏压根不是悬浮的、和主底栏
 * 不是一个东西：主底栏是全屏 HdsTabs 的悬浮栏，本条此前是压进底部窄
 * 带的小 HdsTabs。本版把页内宿主改成与 MainTabs 主栏逐字段同构：全
 * 屏覆盖宿主（宽高 100%、单空 TabContent、barOverlap、barPosition
 * End），悬浮样式整套照抄主栏 tabsFloatingStyle——barSideMargin 定
 * 宽（本机屏宽 366、胶囊保持 306 → 边距 30）、barBottomMargin 仍走
 * 页面传入的 bottomMargin（与主栏同式同值）、gradientMask 启用
 * （maskColor = Theme.gradientMaskColor()、maskHeight 92；r436 在窄
 * 带里撤罩的理由随宿主全屏化消失）、lightColor '#007AFF'、材质同助
 * 手；barWidth 整段撤除。触摸穿透（硬要求）以 SDK 的 HitTestMode 语
 * 义为据：页面外层 Row 与 HdsTabs 本体设 Transparent（自身与子节点
 * 响应、但不阻塞兄弟节点命中），TabContent 的空 Column 设 None（自
 * 身不响应、不阻塞任何节点），scrollable(false) 使宿主无竞争性滑动
 * 识别器；胶囊正下方是列表按多选预留的底部空白带、无点按目标，
 * BrowserLite 当年 Transparent 包栏被网页同收点击的失败模式在此无
 * 落点。内容与两处补偿（r437 bottom:10、r438 left:0）逐字不动：补
 * 偿是悬浮栏内部对自定义 tabBar 内容的排布属性（r437/r438 实测均相
 * 对胶囊量得），只随胶囊几何走——胶囊仍 306×58、距底不变，宿主尺
 * 寸不进胶囊内部排布，像素对齐原样带过来。弹窗回退路径
 * （buildMsBarContent）传 fullHost=false、保持 r441 窄带形态逐字不
 * 变（弹窗内百分比尺寸无确定基准，全屏形态只限页内）。
 */
// r820 多选条改 ArkUI Tabs 真材质宿主（同浏览器底栏）
import { Theme } from '../services/Theme';

/** r446：进多选时操作条宿主的挂载延时（ms）——等 MainTabs 页签栏的
 * HDS 隐藏动画走完再挂，避免两栏同域重叠透叠（用户录屏逐帧实测：
 * 状态翻转后页签栏约 200ms 才收净，此间旧版操作条即刻挂载、与正在
 * 收起的页签栏互相透叠）。两页（HomeTab / FileListView）的挂载闸门
 * 共用此值；退多选不走延时——宿主即刻撤挂、页签栏恢复动画在空域
 * 里播。延时回调内复查多选态，快速反复进出不留错位状态。 */
export const MS_BAR_SWAP_DELAY_MS: number = 420 // r802 等导航栏收净再挂多选栏防重叠;

/** ComponentContent 的参数（字段名与内容组件的属性一一对应） */
export interface MsBarParams {
  page: string;
  /** r751：文件页实例标识（弹窗路径透传给宿主，见 MultiSelectBarHost.instanceId） */
  instanceId?: string;
}

@Builder
export function buildMsBarContent(params: MsBarParams) {
  MultiSelectBarHost({ page: params.page, instanceId: params.instanceId ?? '',
    bottomMargin: 0, fullHost: false })
}

@Component
export struct MultiSelectBarHost {
  /** 'home' = 首页任务多选；'files' = 文件页 / 详细信息页文件多选 */
  page: string = 'home';
  /** r751：宿主实例标识（文件页签 / 详细信息页两份 FileListView 各传
   * 自己的 msInstanceId）；fire 时写 AppStorage 'filesMsBarActionOwner'
   * 认领，消费方核对 owner 防两实例串动作。首页不用，恒空 */
  instanceId: string = '';
  /** 胶囊距页面底边的距离（vp）：首页传 max(bottomInsetVp, 28) + 8、文件
   * 页传宿主的 bottomOffset，与旧胶囊宿主 padding-bottom 同值；弹窗回退
   * 路径传 0（偏移由弹窗 offset 承担） */
  bottomMargin: number = 36;
  /** r442：宿主形态——true（页内直挂，默认）= 全屏覆盖宿主、悬浮样式
   * 与 MainTabs 主底栏同构（barSideMargin 定宽 + gradientMask +
   * lightColor）；false（弹窗回退 buildMsBarContent）= r441 窄带形态
   * （宽 306、高 58 + bottomMargin、barWidth 钉死、无罩），弹窗内百
   * 分比尺寸无确定基准，不套全屏形态 */
  fullHost: boolean = true;
  /** r414 的 AppStorage 通道（迷你栏时代遗留）：MainTabs 自 r417 起不再
   * 写 'msBarPage'（恒空），pageNow 恒回落构造参数；保留无害 */
  @StorageProp('msBarPage') msBarPage: string = '';
  @StorageProp('homeSelectedCount') homeSel: number = 0;
  @StorageProp('homeVisibleCount') homeTotal: number = 0;
  @StorageProp('filesBarSelectedCount') filesSel: number = 0;
  @StorageProp('filesBarVisibleCount') filesTotal: number = 0;
  /** 主题变化时自增，逼 build 里的 Theme.* 表达式重算（与 MainTabs 同款） */
  @State themeTick: number = 0;
  private themeListener: () => void = () => {
    this.themeTick++;
  };

  aboutToAppear(): void {
    Theme.onThemeChanged(this.themeListener);
  }

  aboutToDisappear(): void {
    Theme.offThemeChanged(this.themeListener);
  }

  /** 有效页——msBarPage 非空用它（迷你栏路径遗留），否则用构造参数 page */
  private pageNow(): string {
    return this.msBarPage.length > 0 ? this.msBarPage : this.page;
  }

  private selNow(): number {
    return this.pageNow() === 'home' ? this.homeSel : this.filesSel;
  }

  private totalNow(): number {
    return this.pageNow() === 'home' ? this.homeTotal : this.filesTotal;
  }

  /** 三钮点按：先写动作名、再自增信号，宿主页 Watch 收到后读名执行 */
  private fire(action: string): void {
    const nameKey: string = this.pageNow() === 'home' ? 'homeMsBarActionName' : 'filesMsBarActionName';
    const signalKey: string = this.pageNow() === 'home' ? 'homeMsBarActionSignal' : 'filesMsBarActionSignal';
    if (this.pageNow() === 'files') {
      AppStorage.setOrCreate<string>('filesMsBarActionOwner', this.instanceId);
    }
    AppStorage.setOrCreate<string>(nameKey, action);
    const n: number = AppStorage.get<number>(signalKey) ?? 0;
    AppStorage.setOrCreate<number>(signalKey, n + 1);
  }

  /** 圆钮（48×48、字形 20；禁用态由组件内直读选中数决定，不靠参数传值）
   * r434 起按 demo 口径透明底，r435 真机用户判「没有边框」——纯字形飘在
   * 胶囊上不像钮。r437 改中道：controlBorder 1vp 描边 + systemMaterial +
   * glass() 轻底 + BlurStyle.Thin。但 r439/r440 真机上三钮仍读作圆角方
   * 片（用户：「按钮不是圆的」）——Button 的材质/模糊底板按其自身圆角
   * 几何绘制、不跟手设的 borderRadius 24，方片轮廓出自那块底板。
   * r441（本版）：撤 Button，改确定性圆形构造——48×48 Stack +
   * borderRadius 24 + clip(true) 把描边 / 轻底 / 字形一并裁成正圆；
   * 配方只留描边 + glass() 轻底 + BlurStyle.Thin，撤 systemMaterial
   * （钮本就坐在系统材质栏上，自带材质多余且正是方片嫌疑源）；点按
   * 改容器 onClick，门控照旧（0 选时不触发 fire、opacity 0.35）。 */
  @Builder
  private barButton(icon: Resource, tint: string, action: string) {
    // r833：48 圆钮装在约 55 高的胶囊里，钮边与胶囊边框上下只剩约
    // 4vp、删除钮右缘约 6vp，真机读成贴边（用户：「弹出按钮和边框
    // 贴一起了」）。视觉圆直径 48→40（内层 Stack 描边圆），外层仍
    // 48×48 承接点按——触摸区、排布间距、字形大小全不变，钮边与胶囊
    // 四边各多让出 4vp。
    Stack() {
      Stack() {
        SymbolGlyph(icon).fontSize(20).fontColor([tint])
      }.width(40).height(40).borderRadius(20).clip(true)
      .border({ width: 1, color: Theme.controlBorder() })
      .backgroundColor(Color.Transparent) // r820 坐在真材质胶囊上，不再叠自绘玻璃
    }.width(48).height(48)
    .opacity(this.selNow() > 0 ? 1 : 0.35)
    .onClick(() => {
      if (this.selNow() > 0) {
        this.fire(action);
      }
    })
  }

  /** r433：栏内容（demo 的 toolbarContent 位）——计数区 + 三钮，内容与
   * 旧胶囊内排逐项一致（Row space 24、计数区宽 64、两端内距 12、高 58）；
   * 壳（圆角 / 描边 / 底面）不再自绘，由 HdsTabs 悬浮栏的系统材质承担 */
  @Builder
  private msBarContent() {
    // r828：间隙 24→16——原内容总宽 304 几乎贴满 306 胶囊，框架再加
    // 任何内嵌就把删除钮挤出胶囊；现总宽 280、居中。r833 胶囊放宽
    // 到 318（见 build），两端余量再各多 6。
    Row({ space: 16 }) {
      // 计数区（选中 ≥1 蓝勾、未选 muted 空心圆）
      Row({ space: 6 }) {
        if (this.selNow() > 0) {
          SymbolGlyph($r('sys.symbol.checkmark_circle_fill')).fontSize(20).fontColor(['#007AFF'])
        } else {
          SymbolGlyph($r('sys.symbol.circle')).fontSize(20).fontColor([Theme.muted()])
        }
        Text(`${this.selNow()}/${this.totalNow()}`).fontSize(14).fontColor(Theme.text())
      }.alignItems(VerticalAlign.Center).width(64)
      this.barButton($r('sys.symbol.share'), Theme.text(), 'share')
      this.barButton($r('sys.symbol.square_and_arrow_down'), Theme.text(), 'save')
      this.barButton($r('sys.symbol.trash'), '#FF0000', 'delete')
    }.width('100%').height(64).padding({ left: 12, right: 12 }).translate({ y: -9 })
    // r834：垂直居中补偿 -5→-9。r833 真机截图实测胶囊高约 60vp、
    // 三钮圆心比胶囊中心低约 4vp（用户：「还是靠下没有居中」）——
    // 单页签自定义 tabBar 内容在悬浮栏里的落位比主/浏览器底栏的页签
    // 项更靠下，照抄的 -5 不够；整排（计数 + 三钮）再上移 4vp 对齐
    // 胶囊中心，胶囊几何、钮尺寸与间距全不动。
    .justifyContent(FlexAlign.Center)
    .alignItems(VerticalAlign.Center)
    // r437：底部内距 10 是居中补偿——r435 截图像素实测：材质胶囊高约
    // 55.4vp、其中心比 58 高的内容盒中心高约 5.1vp（悬浮栏把胶囊偏上
    // 绘制、栏区底部留了阴影余量），整排内容（计数 + 三钮）按内容盒
    // 居中便均匀偏下 5.1vp（用户：「按钮偏下」）。Row 加 bottom: 10 后
    // 内容在 48 高的区域里居中、中心上移到胶囊中心；胶囊与宿主几何
    // （宽 306、高 58 + bottomMargin）一概不动。
    // r438：横向同理补偿——r437 真机截图像素实测：计数勾心与三钮字形
    // 心相对本 Row 按代码排布的预期位置整齐右移约 12vp（四处地标实测
    // 偏移 11.7–12.2、误差 ≤0.3vp），即 HdsTabs 给自定义 tabBar 内容
    // 加了一层 +12 的前导内嵌，内容列被整体推右、删除钮几乎贴胶囊右
    // 缘（用户：「按钮偏右」）。本 Row 左内距 12→0 抵消它：内容列实
    // 际跨度回到胶囊内左右各 12 对称。纵向 bottom: 10 不动（r437 已
    // 对齐，r437 截图复测字形心与胶囊中心同高）。
  }

  /** 悬浮样式（r433 自含形态，r435 恢复）：宽度断点小 306 / 中 400 /
   * 大 500（demo 值；断点按 HdsTabs 本体宽选，本体恒 306 故恒走小档）；
   * 材质与主底栏同助手。
   * r436：撤掉 gradientMask——本宿主只有 58 + bottomMargin 高，92 高的
   * 渐变罩塞不进这条窄带，r435 真机上罩色（页底 @40%）在胶囊四周读成
   * 一块平灰矩形（用户：「为什么底下有一块灰色」）；主底栏的罩在全高
   * 宿主里羽化正常，不动。胶囊几何与材质参数不变。
   * r440：撤 barWidth 改 barSideMargin 20（照 MainTabs 主栏口径）——
   * 宿主已放宽到 346（见 build），胶囊宽 = 346 − 2×20 = 306、左右
   * 对称，位置由边距算定、不依赖悬浮栏的居中语义；原 barWidth 三档
   * 在 306 宽宿主下恒走小档 306，本改动不改变胶囊的实际宽与位。
   * r441：r440 真机证伪后精确恢复本 r439 形态——barWidth 三档钉死
   * 回归（本体恒 306、恒走小档），barSideMargin 整字段撤除；全宽
   * 宿主 + barSideMargin 的替代路线同机制、一并否决（定案见头注
   * r441 段）。
   * r442：按 fullHost 分流——页内（true）整套照抄 MainTabs 主栏
   * tabsFloatingStyle：barSideMargin 30（屏宽 366 − 2×30 = 胶囊
   * 306）、gradientMask 启用（页底 @40%、maskHeight 92）、
   * lightColor '#007AFF'、材质同助手，无 barWidth；弹窗回退
   * （false）保持 r441 窄带形态逐字不变（barWidth 三档钉死、无
   * 罩、无 lightColor）。barBottomMargin 两路同走页面传入值。
   * r444：页内路撤掉 gradientMask（诊断性单变量）——r443 真机上
   * 胶囊四周/下方积着一层灰洗（截图实测胶囊下 RGB≈(237,238,240)
   * 对页底 (244,245,246)，两侧透不出内容）；头号嫌疑是罩色
   * @40% 铺在列表底部空白带上读成灰托盘。本版无罩：灰洗消失
   * 则罩是元凶、本版即修复；灰洗原样则它是悬浮栏自带投影、
   * 无 API 开关，问题就此定案。其余逐字不动。
   * r445：恢复页内路 gradientMask（r443 原式，与主底栏同）——
   * r444 真机灰洗不变后审计定案：根源不在罩、也不在投影，而是
   * 布局预留——两页列表多选时底部留白（HomeTab ≈102–110vp、
   * FileListView 同式）高过整条栏带，内容永远到不了栏后方，
   * 两侧自然透不出东西；非多选时留白 0、内容恒从主底栏后穿过，
   * 正是此差。本版已同步撤掉两页的多选留白（两模式恒 0），
   * 内容能滑到栏后，罩按主栏原义羽化。其余逐字不动。
   * r485：页内路 lightColor 改走 Theme.lightEffectColor() 主题分色（浅蓝
   * 深白，与主底栏同口径）；build 里 floatingStyle() 本就挂在 themeTick
   * 表达式上（见 build 注），切外观即时跟变。其余逐字不动。 */
  build() {
    // r820：与浏览器底栏/主底栏逐项同款 ArkUI Tabs 悬浮宿主（真材质生效位）：
    // systemMaterial=Theme.barMaterial()、maskColor 透明、距底 bottomMargin。
    // r828：胶囊宽必须 barWidth 钉死（306/400/500，字段名 smallBarWidth
    // 等，与 HDS 的 smallWidth 不同）——r820 只给 barSideMargin 30 时，
    // 单页签悬浮栏不按边距撑宽，真机胶囊被压到约 166vp，计数+分享钮
    // 之外保存/删除钮全被挤出胶囊外（主/浏览器底栏是四页签、靠页签项
    // 撑宽，sideMargin 才成立，不能类推到单页签自定义内容，同 r441 教训）。
    // barSideMargin 撤除，避免与 barWidth 冲突时谁生效不确定。
    // r833：小档胶囊宽 306→318——本机屏宽 366，左右边距 30→24 与
    // 主底栏 barSideMargin 24 同口径，胶囊内两端各多 6vp 余量；配合
    // barButton 视觉圆 48→40，钮边与胶囊边框四边都有可见间距。弹窗
    // 回退宿主宽同步 306→318 防胶囊溢出宿主。
    Tabs({ barPosition: BarPosition.End, index: 0 }) {
      TabContent() {
        Column().width('100%').height('100%')
          .hitTestBehavior(HitTestMode.None)
      }.tabBar(this.msBarContent)
    }
    .barOverlap(true)
    .vertical(false)
    .scrollable(false)
    .barFloatingStyle({
      systemMaterial: this.themeTick >= 0 ? Theme.barMaterial() : Theme.barMaterial(),
      barWidth: { smallBarWidth: 318, mediumBarWidth: 400, largeBarWidth: 500 },
      barBottomMargin: this.bottomMargin,
      maskColor: Color.Transparent
    })
    .hitTestBehavior(this.fullHost ? HitTestMode.Transparent : HitTestMode.Default)
    .priorityGesture(PanGesture({ fingers: 1, direction: PanDirection.Horizontal, distance: 8 })) // r825 横滑不带动下方卡片
    .width(this.fullHost ? '100%' : 318)
    .height(this.fullHost ? '100%' : 76 + this.bottomMargin)
  }
}
