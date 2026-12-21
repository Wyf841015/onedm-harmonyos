/**
 * 浏览页签（r254 布局改版新增）。
 * 首页：Explore 大 logo（紫色轨道星球 + 媒体小图标 + "Explore"，用户选定图）+“搜索全网资源”
 * 搜索框 + 历史记录 / 我的收藏两个按钮（r582：右上角 ⋯ 菜单按用户指令删除，
 * 原菜单“无痕模式/设置”分别由浏览器菜单隐私开关与底栏设置页签承接）。
 * 点搜索框提交后按现有设置解析输入（网址直开、关键词走默认搜索引擎），进现有 BrowserLite。
 */
import { Theme } from '../services/Theme';
import { NavStore } from '../services/NavStore';
import { SettingsStore } from '../services/SettingsStore';
import { tryRouteShareUrl } from '../services/ShareRoute';
import { uiMaterial } from '@kit.ArkUI';

@Component
export struct BrowseTab {
  /** 顶部安全区高度（vp）：沉浸式下顶栏避让状态栏用，照抄 BrowserLite 同款写法 */
  @StorageProp('topInsetVp') topInsetVp: number = 48;
  @State query: string = '';
  /** r476：起始页三钮（⋯ / 历史记录 / 我的收藏）原地真沉浸光感——华为
   * 2026-12-02 官方回复定案 Toggle 在页面全部区域可用沉浸光感，三钮宿主
   * 换 Toggle(ToggleType.Button) 原地挂材质（官方 demo 配方），r454「只能
   * 搬进标题栏 / 原地只剩玻璃配方」的结论作废。materialColor 用中性白色
   * 半透明（demo 结构：alpha 80 + FFFFFF）；支持性与材质实例只算一次
   * （材质对象不可变，不要每次 build 现造）。三钮各用一个 isOn 状态，
   * onChange 里复位 false 并执行原点击动作。搜索框是输入类、不在官方
   * 全区域名单内，本版一字不动。r477 补：搜索框外壳改走「材质底层」——
   * Stack 底层铺一个 Toggle 纯视觉宿主挂同一份材质（HitTestMode.None
   * 不接手势、无 onChange），TextInput 本体仍一字不动。r478：Stack 改
   * 定高 44——r477 的 Toggle 百分比高在 Stack 内反撑成整页大卡（真机
   * 实证），定高后百分比只跟随 44，详见 build 内搜索框处注。
   * r479：①按钮按后变蓝不退（真机实证，三钮与 FAB 同病）——onChange 里
   * 把 @State 从 false 再赋 false，ArkUI 对基本类型做等值跳过、不触发
   * 重渲染，Toggle 内部选中态没被同步回去，默认 selectedColor 的蓝色
   * 填充就留住了。修法双保险：每个 Toggle 加 selectedColor 透明（选中
   * 态不画填充），且 isOn 改 $$ 双向绑定（toggle.d.ts 已验明 isOn 支持
   * $$）——点按时状态真变 true、复位 false 成为真变化、强制重渲染。
   * ②搜索框弃 Stack 底层方案：底层被上层 Row 盖住且不接手势，
   * interactive 流光出不来（真机看不到材质）；外壳本体改 Toggle 挂
   * 材质，详见 build 内搜索框处注
   * r481：深色模式观感（真机截图实证）——中性材质 tint 此前定死浅色份
   * '#80FFFFFF'，深色下四处（⋯/搜索壳/历史/收藏）被染成中灰实板，比近黑
   * 页底与 #1E1E1E 卡面亮一大截；且 BrowseTab 此前无主题监听，页面活着
   * 时切外观不会重算。修法：材质改由 currentStartBtnMaterial() 按
   * Theme.isDark() 在浅/深两份缓存实例间选（深色 tint 见该方法注），并按
   * r369/r370 同款式加 themeListener + themeTick 让活页切换即时跟随；
   * 搜索壳内「搜索」小钮配色同批跟随主题（见 searchBtnBackground 注）。
   * 浅色全部渲染值与 r476–r480 逐字一致。 */
  @State historyToggleOn: boolean = false;
  @State favToggleOn: boolean = false;
  @State searchToggleOn: boolean = false;
  private startBtnMaterialSupported: boolean = uiMaterial.isImmersiveMaterialSupported();
  /** r481：浅/深两份中性材质实例的缓存（材质对象不可变，按主题各造一份、
   * 切换时换实例——与 Theme.material() 的按 key 缓存同理，不每次 build 现造）。
   * 取值走 currentStartBtnMaterial()，浅色份与 r476–r480 的单份逐字一致。 */
  private startBtnMaterialLight: uiMaterial.ImmersiveMaterial | undefined = undefined;
  private startBtnMaterialDark: uiMaterial.ImmersiveMaterial | undefined = undefined;
  /** r481：主题重画计数（r369/r370 同款式，MainTabs/HomeTab/BrowserLite 通用）。
   * 本页 build 里的 Theme.* 都是静态调用、不读任何 @State，细粒度渲染下
   * 不在任何状态的依赖集里——页面活着时切外观（设置页改主题、光感自动
   * 切换经 Theme.notifyThemeChanged 漏斗）不会重算，材质 tint 与「搜索」
   * 钮配色会冻在旧主题。监听里自增本计数，取材质/钮配色的方法在 build
   * 执行期内读它即挂进依赖集（r384 同理：build 期内方法读 @State 会被
   * 追踪），切外观时整页随之重算。 */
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

  /**
   * r481：当前主题下的起始页中性材质（四处共用：⋯ / 搜索壳 / 历史 / 收藏）。
   * 开头读 themeTick 挂主题依赖（见 themeTick 字段注）。浅色 '#80FFFFFF'
   * 与 r476–r480 逐字一致；深色 '#991E1E1E'——底色取 Theme.surface() 的
   * 深色卡面 #1E1E1E，alpha 99（60%）照 Theme.material() 给 tint 的全应用
   * 口径。白色 tint 在深色近黑页底上合成出中灰实板（r481 真机截图），换
   * 深色 tint 后合成明度落回 #1E1E1E 卡面一带、与深色玻璃底栏同调。
   * style/colorInvert/interactive 两份逐项相同；lightEffect 自 r483 起
   * 按主题分色——浅色份 '#007AFF'、深色份 '#FFFFFF'（用户定版：滑动
   * 光效浅色统一蓝、深色统一白，与 FAB 同口径；lightEffect.color 是
   * ResourceColor、字符串色值合法，uiMaterial.d.ts 已查实）。不支持
   * 材质时返回 undefined（四处回落 r454 玻璃配方，与改前一致）。
   */
  private currentStartBtnMaterial(): uiMaterial.ImmersiveMaterial | undefined {
    if (!this.startBtnMaterialSupported) {
      return undefined;
    }
    if (this.themeTick >= 0 && Theme.isDark()) {
      if (this.startBtnMaterialDark === undefined) {
        this.startBtnMaterialDark = new uiMaterial.ImmersiveMaterial({
          style: uiMaterial.ImmersiveStyle.THIN,
          materialColor: '#991E1E1E',
          colorInvert: true,
          interactive: true,
          lightEffect: { color: '#FFFFFF' }
        });
      }
      return this.startBtnMaterialDark;
    }
    if (this.startBtnMaterialLight === undefined) {
      this.startBtnMaterialLight = new uiMaterial.ImmersiveMaterial({
        style: uiMaterial.ImmersiveStyle.THIN,
        materialColor: '#80FFFFFF',
        colorInvert: true,
        interactive: true,
        lightEffect: { color: '#007AFF' }
      });
    }
    return this.startBtnMaterialLight;
  }

  /** r481：「搜索」小钮底色跟随主题（读 themeTick 挂依赖，同材质口径）。
   * 浅色 rgba(0,122,255,0.12) 与改前逐字一致；Theme 里没有现成的深色蓝
   * 强调口径，深色用 0.32——老底色在深色壳上压成深蓝一团、字发暗，
   * 提高蓝底占比让钮先从深色材质面里浮出来，字色见 searchBtnFontColor。 */
  private searchBtnBackground(): string {
    return (this.themeTick >= 0 && Theme.isDark()) ? 'rgba(0, 122, 255, 0.32)' : 'rgba(0, 122, 255, 0.12)';
  }

  /** r481：「搜索」小钮字色跟随主题。浅色 #007AFF 与改前逐字一致；
   * 深色 #66B2FF（同蓝提亮一档），配 0.32 蓝底在深色下可读。 */
  private searchBtnFontColor(): string {
    return (this.themeTick >= 0 && Theme.isDark()) ? '#66B2FF' : '#007AFF';
  }

  private themeBackground(): string { return this.themeTick >= 0 ? Theme.background() : Theme.background(); }
  private themeText(): string { return this.themeTick >= 0 ? Theme.text() : Theme.text(); }
  private themeMuted(): string { return this.themeTick >= 0 ? Theme.muted() : Theme.muted(); }
  private themeGlass(): string { return this.themeTick >= 0 ? Theme.glass() : Theme.glass(); }
  private themeBorder(): string { return this.themeTick >= 0 ? Theme.controlBorder() : Theme.controlBorder(); }

  /** 提交搜索：空输入进浏览器首页；否则按设置解析（网址直开 / 关键词走搜索引擎） */
  private goSearch(): void {
    const text: string = this.query.trim();
    if (text.length === 0) {
      NavStore.push('BrowserLite');
      return;
    }
    if (tryRouteShareUrl(text)) {
      this.query = '';
      return;
    }
    const url: string = SettingsStore.getInstance().resolveAddressInput(text);
    NavStore.push('BrowserLite', { url: url });
  }

  build() {
    Column() {
      // r582：右上角 ⋯ 钮已删；保留等高顶部留白，logo/搜索框位置不变
      Blank().height(Math.max(this.topInsetVp, 36) + 12 + 40 + 4).width('100%')

      Column({ space: 20 }) {
        // Explore 大 logo（用户选定紫色轨道图，透明底）。固定占位恢复原
        // Search logo 的 34vp 高，图片 160×97；上移量由 -22 收至 -6，
        // logo 底与搜索框间隔对齐原截图（约 20vp），搜索框位置不变。
        Stack({ alignContent: Alignment.Center }) {
          Image($r('app.media.browse_logo_explore'))
            .width(160).height(97).objectFit(ImageFit.Contain)
            .offset({ y: -6 })
        }.width('100%').height(34)

        // “搜索全网资源”搜索框
        // r479：外壳本体改 Toggle(ToggleType.Button) 挂材质——官方 demo
        // 明示 Button 型可包含子组件。r477/r478 的 Stack 底层方案弃用：
        // 底层 Toggle 被上层 Row 盖住、又以 HitTestMode.None 不接手势，
        // interactive 流光根本出不来（真机：搜索框看不到材质）。壳自身
        // 即材质宿主、直接受按压，流光与三钮同调。点壳空白处只触发
        // onChange 复位选中态、无任何动作；输入框与内「搜索」钮是子
        // 组件，命中优先于壳本体（ArkUI 命中自叶节点起、子组件先响应），
        // Toggle 不设任何手势、不拦子组件区域——聚焦/编辑/键盘提交与
        // 点钮路径和改前一致。isOn 用 $$ 双向绑定 + selectedColor 透明
        // （问题一双保险，类头注）：点壳后状态真变化再复位，选中蓝不
        // 残留。材质支持时背景透明交材质接管；不支持时回落玻璃配方
        // （glass 底 + Thin 模糊 + 描边，与三钮同构挂在 Toggle 本体上；
        // 模糊/描边为条件式、支持时关掉防双层边，与三钮一致，见 r482）。壳高 44
        // 是定数（输入高 44、无纵向 padding），Toggle 与内 Row 双双
        // 定高，无百分比、无反撑路径（r478 教训）；TextInput 本体与
        // 「搜索」钮的蓝身份色一字未动（r481 起配色跟随主题，浅色值不变）
        Toggle({ type: ToggleType.Button, isOn: $$this.searchToggleOn }) {
          Row({ space: 8 }) {
            SymbolGlyph($r('sys.symbol.magnifyingglass')).fontSize(16).fontColor([this.themeMuted()])
            TextInput({ placeholder: '搜索全网资源', text: this.query })
              .layoutWeight(1).height(44).backgroundColor(Color.Transparent).border({ width: 0 })
              .fontColor(this.themeText()).placeholderColor(this.themeMuted())
              .onChange((v: string) => {
                this.query = v;
              })
              .onSubmit(() => {
                this.goSearch();
              })
            // r481：钮配色跟随主题（尺寸/圆角/onClick 不动，取值见 searchBtnBackground 注）
            Button('搜索').padding({ left: 16, right: 16 }).height(36).borderRadius(18).fontSize(14)
              .backgroundColor(this.searchBtnBackground()).fontColor(this.searchBtnFontColor())
              .onClick(() => {
                this.goSearch();
              })
          }.padding({ left: 16, right: 8 }).width('100%').height(44)
        }.height(44).borderRadius(22).margin({ left: 24, right: 24 })
        .selectedColor(Color.Transparent)
        .backgroundColor(this.startBtnMaterialSupported ? Color.Transparent : this.themeGlass())
        .backgroundBlurStyle(this.startBtnMaterialSupported ? BlurStyle.NONE : BlurStyle.Thin)
        .border({ width: this.startBtnMaterialSupported ? 0 : 1, color: this.themeBorder() })
        .systemMaterial(this.currentStartBtnMaterial())
        .onChange(() => {
          this.searchToggleOn = false;
        })

        // 历史记录 / 我的收藏
        Row({ space: 12 }) {
          Toggle({ type: ToggleType.Button, isOn: $$this.historyToggleOn }) {
            Text('历史记录').fontSize(15).fontColor(this.themeText())
          }.layoutWeight(1).height(44).borderRadius(22).margin(0)
            // r476：同 ⋯ 钮——Toggle 承载原地真材质，不支持时回落玻璃配方
            // r479：selectedColor 透明 + isOn $$ 绑定，防选中蓝残留（类头注）
            .backgroundColor(this.startBtnMaterialSupported ? Color.Transparent : this.themeGlass())
            .backgroundBlurStyle(this.startBtnMaterialSupported ? BlurStyle.NONE : BlurStyle.Thin)
            .border({ width: this.startBtnMaterialSupported ? 0 : 1, color: this.themeBorder() })
            .systemMaterial(this.currentStartBtnMaterial())
            .selectedColor(Color.Transparent)
            .onChange((isOn: boolean) => {
              this.historyToggleOn = false;
              if (isOn) {
                NavStore.push('History');
              }
            })
          Toggle({ type: ToggleType.Button, isOn: $$this.favToggleOn }) {
            Text('我的收藏').fontSize(15).fontColor(this.themeText())
          }.layoutWeight(1).height(44).borderRadius(22).margin(0)
            // r476：同 ⋯ 钮——Toggle 承载原地真材质，不支持时回落玻璃配方
            // r479：selectedColor 透明 + isOn $$ 绑定，防选中蓝残留（类头注）
            .backgroundColor(this.startBtnMaterialSupported ? Color.Transparent : this.themeGlass())
            .backgroundBlurStyle(this.startBtnMaterialSupported ? BlurStyle.NONE : BlurStyle.Thin)
            .border({ width: this.startBtnMaterialSupported ? 0 : 1, color: this.themeBorder() })
            .systemMaterial(this.currentStartBtnMaterial())
            .selectedColor(Color.Transparent)
            .onChange((isOn: boolean) => {
              this.favToggleOn = false;
              if (isOn) {
                NavStore.push('Bookmarks');
              }
            })
        }.padding({ left: 24, right: 24 }).width('100%')
      }.layoutWeight(1).justifyContent(FlexAlign.Center).width('100%')
      // 用户要求整体上移：搜索框移到原 Explore 图标位置（上移 logo 占位
      // 34 + 间隔 20 = 54vp），按钮跟随，组内间隔不变
      .offset({ y: -54 })
    }.width('100%').height('100%').backgroundColor(this.themeBackground())
  }
}
