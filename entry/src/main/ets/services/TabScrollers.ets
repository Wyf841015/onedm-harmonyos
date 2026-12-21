/**
 * 首页 / 文件页任务列表的 Scroller（r422 新增，照 HGhubX HomeScrollers 同款）。
 *
 * 做成模块级单例的原因：同一对实例要被两处引用——
 * - HomeTab / FileListView：传给各自的 List 作 scroller；
 * - MainTabs：传给 Home 目标页的 bindToScrollable([...])，让宿主标题栏
 *   的系统滚动效果（IMMERSIVE_GRADIENT_BLUR 渐变模糊）跟随两个列表的
 *   滚动同步变化（官方《HdsNavDestination》文档推荐用法：用
 *   bindToScrollable 绑定导航组件与可滚动容器后再用滚动相关功能）。
 * 两边必须是同两个对象，绑定才有效，故不放任何一方的 @State/私有字段。
 */
export class TabScrollers {
  /** 首页任务 List 的控制器 */
  static home: Scroller = new Scroller();
  /** 文件页 List 的控制器 */
  static files: Scroller = new Scroller();
  /** r424：设置页签根 Scroll 的控制器（设置页签改托管标题栏后绑定用，
   * 与上两例同理：Settings 页签实例与 MainTabs 的 bindToScrollable 必须
   * 引用同一实例，绑定才有效） */
  static settings: Scroller = new Scroller();
}

/**
 * 底部页签栏显隐跟踪器（每页一个实例，与 TabScrollers 同处一文件）。
 * 2026-12-20 用户定版：主导航栏固定贴底，只有滑到底部才消失——
 * 推翻 r451「下滑 10vp 隐藏 / 上滑 5vp 出现」的方向判定（文件页下滑
 * 中途栏就缩没、设置页滚动范围短在底部回弹时反复触发显隐动画，
 * 栏往上飘）。新判定：
 * - atEnd（官方 Scroller.isAtEnd()，页面在滚动回调里传入）且
 *   yOffset > 0（内容确实可滚、不是一屏装下）才隐藏，并记下到底
 *   时的 offset 作锚点；
 * - 隐藏后须上滑离开底部超过 24vp 才恢复：底部弹簧越界（offset
 *   超过锚点）与回弹落回锚点都不改判，不反复播显隐动画、不上飘；
 * - offset ≤ 0（到顶）恒恢复显示；
 * - reset 后首个回调只重对状态不判定（避免切页签时以旧锚点误判）。
 * 结果写 AppStorage 'tabBarScrollHidden' 本体，MainTabs 以
 * @StorageProp 镜像消费，显隐本体走 MainTabs 的
 * syncTabBarVisibility（控制器隐藏动画）。
 * suppressed（多选）期间不判定且强制复位：多选的显隐由 MainTabs 的
 * 多选判据独占，滚动隐藏状态不得进出多选。
 */
export class TabBarScrollHideTracker {
  private endAnchorY: number = 0;
  private anchorValid: boolean = false;
  private hidden: boolean = false;

  feed(yOffset: number, suppressed: boolean, atEnd: boolean): void {
    if (suppressed) {
      this.reset();
      return;
    }
    if (!this.anchorValid) {
      this.anchorValid = true;
      this.endAnchorY = yOffset;
      if (yOffset <= 0) {
        this.applyHidden(false);
      }
      return;
    }
    if (yOffset <= 0) {
      this.applyHidden(false);
      return;
    }
    if (!this.hidden) {
      if (atEnd) {
        this.endAnchorY = yOffset;
        this.applyHidden(true);
      }
    } else if (atEnd) {
      // 锚点取到底区间的最小 offset（真底部）：首次到底回调可能已在
      // 弹簧越界区，回弹落回真底部时不因越界量误判离开底部
      if (yOffset < this.endAnchorY) {
        this.endAnchorY = yOffset;
      }
    } else if (yOffset <= this.endAnchorY - 24) {
      this.applyHidden(false);
    }
  }

  /** 复位为显示并作废锚点（切页签 / 进出多选 / 页面重现时由消费侧调用；
   * 本类自身也在 suppressed 喂入时自调） */
  reset(): void {
    this.anchorValid = false;
    this.endAnchorY = 0;
    this.applyHidden(false);
  }

  private applyHidden(value: boolean): void {
    this.hidden = value;
    // 仅在与存储本体分叉时写：MainTabs 在切页签 / 多选变化时也会复位
    // 该键，分叉时以本类判定为准回写，下一次滚动回调即自愈
    if ((AppStorage.get<boolean>('tabBarScrollHidden') ?? false) !== value) {
      AppStorage.setOrCreate<boolean>('tabBarScrollHidden', value);
    }
  }
}

/**
 * r427：文件页签托管标题栏 bottomBuilder 的总高（vp）——文件页的搜索行
 * 与筛选分段行自 r427 起住进 Home 目标页标题栏的 bottomBuilder（与首页
 * 分段行同托管位置、同系统材质，见 MainTabs 的 filesBarBottom），栏侧
 * 声明高与内容侧占位必须同源一数，故放本文件供 MainTabs（声明 bottom
 * 高度）与 FilesTab（算 FileListView 的 barTopInset）共读。
 * 推导（与 FileListView 页内两行的现行度量逐项一致）：
 * - 搜索行区 56 = 行上 padding 8 + 输入框高 40 + 行下 padding 8；
 * - 分段行区 44 = SegmentButton 轨道约 36（fontSize 14 + buttonPadding
 *   上下各 8，与首页分段同选项、r363 已定版轨道高）+ 行下 padding 8；
 * 合计 100（与 r425 玻璃带 filesZoneH 的实测估值 56 + 44 互证）。
 */
export const FILES_BAR_BOTTOM_HEIGHT: number = 100;

/**
 * r430：首页页签托管标题栏 bottomBuilder 的总高（vp）——首页自分段行
 * 之下再加一行搜索行（用户定版：删标题行 🔍 钮、搜索框固定在页面上，
 * 位置与文件页一样住进标题栏）。栏侧声明高与 HomeTab 的 barSpacerH
 * 占位必须同源一数，故与 FILES_BAR_BOTTOM_HEIGHT 同放本文件共读。
 * 推导（与现行度量逐项一致）：
 * - 分段行区 44 = SegmentButton 轨道约 36 + 行下距 8（r363 定版，
 *   homeBarSegmentRow 原高）；
 * - 搜索行区 56 = 行上 padding 8 + 输入框高 40 + 行下 padding 8
 *   （与 filesBarBottom 搜索区同度量）；
 * 合计 100。
 */
export const HOME_BAR_BOTTOM_HEIGHT: number = 100;
