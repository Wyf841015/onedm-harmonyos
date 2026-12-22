/**
 * 主题（原创实现）
 * 对应原 1DM 的主题与个性化：浅色/深色/跟随系统 + 强调色，以及沉浸光感材质强度。
 * 各页面用这里的颜色画背景、卡片和文字，换主题时整应用一起变。
 */
import { uiMaterial } from '@kit.ArkUI';
import { hdsMaterial, SystemMaterialParams } from '@kit.UIDesignKit';
import { ConfigurationConstant } from '@kit.AbilityKit';
import common from '@ohos.app.ability.common';
import { SettingsStore } from './SettingsStore';

export class Theme {
  /** 主题变化监听（光感自动切换、材质强度变化时通知各页面刷新） */
  private static listeners: Array<() => void> = [];

  static onThemeChanged(fn: () => void): void {
    if (!Theme.listeners.includes(fn)) {
      Theme.listeners.push(fn);
    }
  }

  static offThemeChanged(fn: () => void): void {
    Theme.listeners = Theme.listeners.filter((f) => f !== fn);
  }

  static notifyThemeChanged(): void {
    // r370：先把应用主题传播到窗口颜色模式（HDS 原生组件 / sys.color 资源
    // 只认窗口模式、不认应用内主题，见 applyColorMode 注），再通知各页面重画
    Theme.applyColorMode();
    for (const fn of Theme.listeners) {
      fn();
    }
  }

  // ---------------- r370：应用主题 → 窗口颜色模式传播 ----------------
  // 本应用的主题是应用内自管（SettingsStore.themeMode），此前从未传播到
  // 窗口：EntryAbility 只设了全屏布局与系统栏透明色，全应用无一处
  // setColorMode。后果是只认窗口颜色模式的渲染层永远停在系统模式（真机
  // 系统为浅色）：HdsTabs 悬浮底栏的 HDS 材质（barFloatingStyle 的
  // systemMaterialEffect，ADAPTIVE 自适应窗口模式）切深色后仍是浅色玻璃、
  // 图标深色（用户 r369 截图实证）；分段的 sys.color 资源同理（选中胶囊
  // 在深色下仍是浅色白片）。应用自绘层（Theme.* 颜色）则按 themeMode 走，
  // 两套口径劈叉。修法：主题变更的统一漏斗 notifyThemeChanged（设置页
  // autoSave 与光感切主题都经它）里把 themeMode 映射到
  // ApplicationContext.setColorMode（API 11 起，应用级颜色模式）：
  // dark → COLOR_MODE_DARK、light → COLOR_MODE_LIGHT、
  // system → COLOR_MODE_NOT_SET（跟随系统，与该选项语义一致；注意
  // Theme.isDark() 对 'system' 恒按浅色画应用自绘层，是既有口径、本版不动）。
  /** 应用上下文（EntryAbility 启动时注入；未注入时传播自动跳过） */
  private static appContext: common.ApplicationContext | null = null;

  // r751（审查表 Theme:91 ✅）：系统当前是否深色（EntryAbility 启动时以
  // context.config.colorMode 初始化、onConfigurationUpdate 时更新）。
  // themeMode='system' 时 isDark() 读它，不再恒按浅色画自绘层。
  private static systemDark: boolean = false;
  /** setSystemDark 通知进行中：applyColorMode 据此跳过，避免系统模式
   * 变化 → notify → setColorMode(NOT_SET) → 再次配置变更的回环 */
  private static updatingSystemDark: boolean = false;

  /**
   * r751：登记系统深浅。值未变直接返回；notify=false 只登记不通知
   * （启动初始化用）；仅 themeMode='system' 时才通知各页面重画
   * （dark/light 是应用内定死模式，系统变化不影响自绘层）。
   */
  static setSystemDark(dark: boolean, notify: boolean = true): void {
    if (Theme.systemDark === dark) {
      return;
    }
    Theme.systemDark = dark;
    if (!notify || Theme.updatingSystemDark ||
      SettingsStore.getInstance().themeMode !== 'system') {
      return;
    }
    Theme.updatingSystemDark = true;
    try {
      Theme.notifyThemeChanged();
    } finally {
      Theme.updatingSystemDark = false;
    }
  }

  // r375：上次实际下发到窗口的颜色模式（null = 还没下发过）。notifyThemeChanged
  // 是每次设置保存的尾链都会走的漏斗，旧实现无条件 setColorMode——每次拨
  // 开关都触发一次窗口级配置变更，疑似令 UI 重播种、开关 onChange 二次触发
  // 弹回旧值（r374 ToggleDiag 日志实证：每点一次先新值、约 0–1 秒后旧值）。
  // 改为仅当映射出的模式与上次实际下发值不同才调用；启动时字段为空，
  // setAppContext 的首次下发照常走通。
  private static lastAppliedColorMode: ConfigurationConstant.ColorMode | null = null;

  static setAppContext(ctx: common.ApplicationContext): void {
    Theme.appContext = ctx;
    Theme.applyColorMode();
  }

  /** 按当前 SettingsStore.themeMode 设置应用级颜色模式（与上次下发同值时跳过，不重复触发窗口配置变更） */
  static applyColorMode(): void {
    if (Theme.updatingSystemDark) {
      return;
    }
    const ctx: common.ApplicationContext | null = Theme.appContext;
    if (ctx === null) {
      return;
    }
    try {
      const mode: string = SettingsStore.getInstance().themeMode;
      let target: ConfigurationConstant.ColorMode = ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET;
      if (mode === 'dark') {
        target = ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
      } else if (mode === 'light') {
        target = ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT;
      }
      if (Theme.lastAppliedColorMode === target) {
        return;
      }
      ctx.setColorMode(target);
      Theme.lastAppliedColorMode = target;
    } catch (e) {
      // 颜色模式设置失败只影响系统渲染层跟色，应用自绘层不受影响，吞掉不崩
    }
  }

  /** 当前是不是深色主题（r751：'system' 跟随系统登记值 systemDark） */
  static isDark(): boolean {
    const mode: string = SettingsStore.getInstance().themeMode;
    if (mode === 'dark') {
      return true;
    }
    if (mode === 'light') {
      return false;
    }
    return Theme.systemDark;
  }

  /**
   * 页面背景色。r307 用户指令：浅色页面底色由白改灰 #F2F3F5（用户原话
   * “全部改为灰色，我说是底色”）；r348 起卡片不再与页底同色（见 surface），
   * 本函数只管页底，仍为 #F2F3F5；深色 #121212 不变。
   */
  static background(): string {
    return Theme.isDark() ? '#121212' : '#F2F3F5';
  }

  /**
   * r433：悬浮栏 gradientMask 的罩色——页底色加 40% alpha（0x66），照华为
   * 工单 D657224 demo 的 #66F1F3F5（= 浅色页底 #F2F3F5 @ 40%）；深色自动
   * 跟深色页底 #121212 → #66121212，不写死浅色。MainTabs 主底栏与多选
   * 操作条宿主共用。
   */
  static gradientMaskColor(): string {
    return Theme.withAlpha(Theme.background(), '66');
  }

  /**
   * 卡片/输入框底色。r348 用户指令：浅色卡片改纯白 #FFFFFF——此前与页底
   * 同为 #F2F3F5，真机上卡片与灰页底糊成一片（用户红圈对照奇妙下载的白卡）；
   * 本函数全部消费方均为卡片/行/输入类表面（设置行、任务卡、文件行、各列表
   * 卡等），故直接改本函数一处全局生效；深色 #1E1E1E 不变。
   */
  static surface(): string {
    return Theme.isDark() ? '#1E1E1E' : '#FFFFFF';
  }

  /** 主文字颜色 */
  static text(): string {
    return Theme.isDark() ? '#FFFFFF' : '#000000';
  }

  /** 次要文字颜色 */
  static muted(): string {
    return Theme.isDark() ? '#AAAAAA' : '#808080';
  }

  /** 强调色（用户在设置里选的） */
  static accent(): string {
    return SettingsStore.getInstance().accentColor;
  }

  // ---------------- 沉浸光感（API 26 / HarmonyOS 7.0 的 uiMaterial） ----------------

  /**
   * 材质厚度选项：thin / regular / thick = 薄 / 中 / 厚。
   * 只保留三档：原来的“弱/最强”是在描述“效果强弱”，容易和“厚薄”读反——
   * 薄档更透、底下的内容看得更清楚，反而更像玻璃；所以改成直接写厚薄。
   */
  static readonly MATERIAL_LEVELS: Array<string> = ['thin', 'regular', 'thick'];

  /** 当前设置的厚度（thin/regular/thick）；旧值 ultra 归到 thick */
  static materialStrength(): string {
    let v: string = SettingsStore.getInstance().materialStrength;
    if (v === 'ultra') {
      v = 'thick';
    }
    return Theme.MATERIAL_LEVELS.includes(v) ? v : 'regular';
  }

  /** 厚度 → 系统的 ImmersiveStyle */
  static styleOf(level: string): uiMaterial.ImmersiveStyle {
    // r818 通透重映射：设置三档整体下移一档（薄→ULTRA_THIN、中→THIN、
    // 厚→REGULAR），对齐官方工具栏/搜索框/通用面分工；已存设置不改值，
    // 只改映射，厚档也不再是强模糊的 THICK。
    if (level === 'thin') {
      return uiMaterial.ImmersiveStyle.ULTRA_THIN;
    }
    if (level === 'regular') {
      return uiMaterial.ImmersiveStyle.THIN;
    }
    return uiMaterial.ImmersiveStyle.REGULAR;
  }

  /** r818：弹窗/菜单专用档位——比通用面厚一档保可读（薄→THIN、
   * 中→REGULAR、厚→THICK），但不再用 ULTRA_THICK 强模糊压成灰雾。 */
  static dialogStyleOf(level: string): uiMaterial.ImmersiveStyle {
    return Theme.styleOf(level); // r820 全仓统一浏览器底栏档位，不再弹窗加厚
  }

  /** 厚度中文名（设置页/诊断行用） */
  static materialStrengthLabel(level?: string): string {
    const v: string = level ?? Theme.materialStrength();
    if (v === 'thin') {
      return '薄';
    }
    if (v === 'regular') {
      return '中';
    }
    return '厚';
  }

  /**
   * 给颜色加透明度：官方 FAQ 明确——materialColor 传不透明纯色会**把材质完全盖掉**，
   * 只剩纯色背景。强调色（#007DFF）就是不透明的，所以必须转成 #AARRGGBB。
   */
  static withAlpha(color: string, alphaHex: string): string {
    const c: string = (color ?? '').trim();
    if (!c.startsWith('#') || c.length !== 7) {
      return c;
    }
    return `#${alphaHex}${c.substring(1)}`;
  }

  /** 底部 Tabs 栏用的材质（barFloatingStyle 里必须是实体对象，不能传 undefined）。
   * 全仓唯一调用方是 BrowserLite 浏览器底栏（普通 Tabs 的 FloatingTabBarStyle
   * 没有 lightColor 字段，栏光效全靠本实例驱动）。r485：补 interactive +
   * lightEffect 主题分色（浅蓝深白，lightEffectColor），与全应用同口径；
   * 本方法每次现造、无缓存，取色即调用时当前主题。 */
  private static barMaterialCache: Map<string, uiMaterial.ImmersiveMaterial> =
    new Map<string, uiMaterial.ImmersiveMaterial>();

  static barMaterial(): uiMaterial.ImmersiveMaterial {
    // r821 缓存：原每次 build 现造新实例，底栏材质反复重建折射层，是卡顿源之一
    const key: string = `${Theme.materialStrength()}|${Theme.isDark() ? 'd' : 'l'}`;
    const cached: uiMaterial.ImmersiveMaterial | undefined = Theme.barMaterialCache.get(key);
    if (cached !== undefined) {
      return cached;
    }
    const made: uiMaterial.ImmersiveMaterial = new uiMaterial.ImmersiveMaterial({
      style: Theme.styleOf(Theme.materialStrength()),
      interactive: true,
      lightEffect: { color: Theme.lightEffectColor() },
      applyShadow: false
    });
    Theme.barMaterialCache.set(key, made);
    return made;
  }

  /** r823：弹窗按钮统一更多菜单格子半透明白（用户定，推翻 r821 纯白实底）——
   * 与 menuCellBg 同值（浅 45% 白/深 8% 白），透出弹窗模糊背板；全仓弹窗
   * 按钮共用本工厂一处改齐。蓝色主钮保留身份色不在此列。 */
  static dialogBtnBg(): string {
    return Theme.menuCellBg();
  }

  /** r822：所有弹窗统一模糊背景（用户定）——CustomDialogControllerOptions
   * 显式给 backgroundBlurStyle，不再只靠 systemMaterial 薄档（真机读作
   * 几乎透明、无模糊感）。档位跟设置厚度走且比通用面厚一档保证可感知：
   * 薄→COMPONENT_REGULAR、中→COMPONENT_THICK、厚→COMPONENT_ULTRA_THICK
   * （官方弹窗默认档）。与 systemMaterial 同配：材质给折射/流光，
   * 本项给背板模糊；backgroundColor 保持透明（官方：设模糊时勿设实色底）。 */
  static dialogBlurStyle(): BlurStyle {
    const level: string = Theme.materialStrength();
    if (level === 'thin') {
      return BlurStyle.COMPONENT_REGULAR;
    }
    if (level === 'regular') {
      return BlurStyle.COMPONENT_THICK;
    }
    return BlurStyle.COMPONENT_ULTRA_THICK;
  }

  /**
   * 主页 HdsTabs 底栏用的材质参数（r280 起）：HDS 组件不收 uiMaterial 的
   * ImmersiveMaterial，只收 SystemMaterialParams（类型 + 档位）。
   * r283 起曾改为 ADAPTIVE/ADAPTIVE 做单变量验证：r281 在 IMMERSIVE 下加了
   * lightColor + animationDuration(300)，用户真机仍无流光，怀疑系统编排的
   * 光效只在 ADAPTIVE 材质下跑，于是底栏档位一度与设置里的厚度脱钩，
   * 用户调薄/中/厚底栏纹丝不动。
   * r418 只把档位接回设置：类型保持 ADAPTIVE 不动（流光编排疑只在该类型
   * 下跑，单变量原则不碰它），档位按设置厚度映射（厚→EXQUISITE、
   * 中→GENTLE、薄→SMOOTH，与 titleBarMaterialParams 同一张表）。
   */
  static hdsBarMaterialParams(): SystemMaterialParams {
    const s: string = Theme.materialStrength();
    // r818：HDS 栏档位同步下移一档（厚→GENTLE、中/薄→SMOOTH），减灰雾
    let level: hdsMaterial.MaterialLevel = hdsMaterial.MaterialLevel.SMOOTH;
    if (s === 'thick') {
      level = hdsMaterial.MaterialLevel.GENTLE;
    }
    return {
      materialType: hdsMaterial.MaterialType.IMMERSIVE, // r819 与浏览器底栏/标题栏统一 IMMERSIVE（原 ADAPTIVE 灰雾，流光待真机验）
      materialLevel: level
    };
  }

  /**
   * 目标页原生标题栏用的材质参数（r288 A6 新增）：类型 IMMERSIVE、档位跟设置里的
   * 沉浸光感厚度（厚→EXQUISITE、中→GENTLE、薄→SMOOTH）——即 r283 之前
   * hdsBarMaterialParams 的映射。底栏的 hdsBarMaterialParams 自 r283 起是
   * ADAPTIVE 测试配置，两者互不影响，本助手不改它。
   */
  static titleBarMaterialParams(): SystemMaterialParams {
    const s: string = Theme.materialStrength();
    // r818：HDS 栏档位同步下移一档（厚→GENTLE、中/薄→SMOOTH），减灰雾
    let level: hdsMaterial.MaterialLevel = hdsMaterial.MaterialLevel.SMOOTH;
    if (s === 'thick') {
      level = hdsMaterial.MaterialLevel.GENTLE;
    }
    return {
      materialType: hdsMaterial.MaterialType.IMMERSIVE,
      materialLevel: level
    };
  }

  /**
   * r484：滑动光效（lightEffect）的主题分色——用户定版：浅色模式统一蓝
   * '#007AFF'、深色模式统一白 '#FFFFFF'。r483 只给 FAB 与浏览起始页四钮的
   * 手写实例分了色，其余走本工厂的表面（顶栏按钮 / 搜索框 / 菜单钮等）仍是
   * 写死白光；自本版起工厂所有带 interactive 的构造统一经此助手取色。
   * 材质实例不可变且按缓存复用、光效色在构造时定死，故各缓存键必须并入
   * 主题维度（见 material() / immersive() / immersiveUngated() 的键），
   * 否则先建的那份会被另一主题错误复用。
   */
  static lightEffectColor(): string {
    return Theme.isDark() ? '#FFFFFF' : '#007AFF';
  }

  /** 给 CustomDialogControllerOptions 用：一定要拿到实例（那里的类型不接受 undefined） */
  static materialOrFallback(): uiMaterial.ImmersiveMaterial {
    // r818：弹窗/菜单走 dialogStyleOf（比通用面厚一档保可读、不再强模糊）；
    // immersiveUngated 带 interactive + 主题分色光效且必交实例，满足弹窗
    // options 不接受 undefined 的类型要求。
    return Theme.barMaterial(); // r825 弹窗/菜单与底栏同一缓存实例
  }

  /** 缓存：key = 厚度|色调|主题，避免每次 build 都 new（材质实例是不可变的）；
   * r484 起并入主题维度——光效色随主题分色（见 lightEffectColor），不并入
   * 主题的话浅色先建的蓝光实例会被深色错误复用、反之亦然 */
  private static materialCache: Map<string, uiMaterial.ImmersiveMaterial> = new Map<string, uiMaterial.ImmersiveMaterial>();
  /** 设备是否支持（运行期不变，只查一次） */
  private static supportChecked: boolean = false;
  private static supported: boolean = false;

  /**
   * 设备材质档位。注意枚举值容易看反：
   * - EXQUISITE = 0：高算力设备（Mate 80 Pro 这类旗舰就是 0）；
   * - GENTLE = 1：中算力；SMOOTH = 2：低算力。
   * 0 不是“不支持”，只是档位名。档位只决定效果强弱，不决定能不能用；
   * 能不能用只看 isImmersiveMaterialSupported()。
   * 之前这里把 0 当成最低档直接返回 undefined，导致旗舰机上 Theme.material()
   * 永远返回 undefined，所有 systemMaterial 都成了空操作——这就是用户反馈
   * “蓝色按钮/下拉菜单的沉浸光感没生效”的根因。
   */
  private static materialLevelValue(): number {
    try {
      const raw: string = `${uiMaterial.getGlobalMaterialLevel()}`;
      const n: number = parseInt(raw, 10);
      return isNaN(n) ? -1 : n;
    } catch (e) {
      return -1;
    }
  }

  /** 设备是否支持沉浸光感材质（API 26+ 且设备算力档位达标） */
  static supportsMaterial(): boolean {
    if (!Theme.supportChecked) {
      Theme.supportChecked = true;
      try {
        Theme.supported = uiMaterial.isImmersiveMaterialSupported();
      } catch (e) {
        Theme.supported = false;
      }
    }
    return Theme.supported;
  }

  /**
   * 组件用的沉浸光感材质：`.systemMaterial(Theme.material())`。
   * - 厚度读设置里的「玻璃厚度」，改了之后下次 build 即生效（缓存按厚度区分）；
   * - 传 tint（通常是强调色）时用 materialColor 给玻璃上色，保留主/次按钮的层次；
   * - 设备不支持或接口不可用时返回 undefined（组件回落到 glass() + 磨砂）。
   */
  static material(tint?: string): uiMaterial.ImmersiveMaterial | undefined {
    if (!Theme.supportsMaterial()) {
      return undefined;
    }
    // 档位（EXQUISITE=0/GENTLE=1/SMOOTH=2）只决定效果强弱，不决定能不能用。
    // 之前这里在 level===0 时返回 undefined，把高算力旗舰误判成不支持，
    // 导致所有 systemMaterial 都成了空操作。已删掉这层误判。
    const level: string = Theme.materialStrength();
    const color: string = tint ?? '';
    if (color.length === 0) {
      return Theme.barMaterial(); // r825 无色调材质全包复用底栏同一实例
    }
    const key: string = `${level}|${color}|${Theme.isDark() ? 'd' : 'l'}`;
    const cached: uiMaterial.ImmersiveMaterial | undefined = Theme.materialCache.get(key);
    if (cached !== undefined) {
      return cached;
    }
    let made: uiMaterial.ImmersiveMaterial | undefined = undefined;
    try {
      const style: uiMaterial.ImmersiveStyle = Theme.styleOf(level);
      if (color.length === 0) {
        made = new uiMaterial.ImmersiveMaterial({
          style: style,
          // 按压有弹性形变，触摸有流光，和系统弹窗观感一致
          interactive: true,
          lightEffect: { color: Theme.lightEffectColor() },
          applyShadow: false // r820 与浏览器底栏统一无阴影
        });
      } else {
        made = new uiMaterial.ImmersiveMaterial({
          style: style,
          // r818：40% 透明度（原 60% 偏奶）：不透明 materialColor 会盖掉材质（官方 FAQ）
          materialColor: Theme.withAlpha(color, '66'),
          interactive: true,
          lightEffect: { color: Theme.lightEffectColor() },
          applyShadow: false // r820 与浏览器底栏统一无阴影
        });
      }
    } catch (e) {
      made = undefined;
    }
    if (made !== undefined) {
      Theme.materialCache.set(key, made);
    }
    return made;
  }

  /** r349：按 ImmersiveStyle 显式取材质的缓存（key = style 枚举值|主题，r484 起
   * 并入主题维度——光效色随主题分色，见 lightEffectColor；键型随之由 number
   * 改为 string），与 material() 的「厚度|色调|主题」缓存分开。本助手给页眉带 /
   * 顶部按钮 / 分段轨道这类整片表面用：无色调，构造参数与 material() 同
   * （interactive 按压形变 + 主题分色流光 + 材质阴影），同一 style 全局共用
   * 一个实例（材质对象不可变，不要每次 build 现造——HDS 的 init-only 参数
   * 已被现造新对象坑过）。不传 style 时用当前设置厚度映射的 style，与全应用
   * 其它 uiMaterial 表面（弹窗、底栏）同一套厚度体系。设备不支持返回
   * undefined（.systemMaterial(undefined) 即不挂材质，调用方走 glass + 磨砂回落）。 */
  private static immersiveCache: Map<string, uiMaterial.ImmersiveMaterial> =
    new Map<string, uiMaterial.ImmersiveMaterial>();

  static immersive(style?: uiMaterial.ImmersiveStyle): uiMaterial.ImmersiveMaterial | undefined {
    if (!Theme.supportsMaterial()) {
      return undefined;
    }
    const s: uiMaterial.ImmersiveStyle = style ?? Theme.styleOf(Theme.materialStrength());
    if (s === Theme.styleOf(Theme.materialStrength())) {
      return Theme.barMaterial(); // r825 当前档位复用底栏实例
    }
    const key: string = `${s as number}|${Theme.isDark() ? 'd' : 'l'}`;
    const cached: uiMaterial.ImmersiveMaterial | undefined = Theme.immersiveCache.get(key);
    if (cached !== undefined) {
      return cached;
    }
    let made: uiMaterial.ImmersiveMaterial | undefined = undefined;
    try {
      made = new uiMaterial.ImmersiveMaterial({
        style: s,
        interactive: true,
        lightEffect: { color: Theme.lightEffectColor() },
        applyShadow: false // r820 与浏览器底栏统一无阴影
      });
    } catch (e) {
      made = undefined;
    }
    if (made !== undefined) {
      Theme.immersiveCache.set(key, made);
    }
    return made;
  }

  /** r358 诊断：无门控版材质缓存（与 immersiveCache 分开，key = style 枚举值|主题，
   * r484 起并入主题维度——光效色随主题分色，见 lightEffectColor；键型随之由
   * number 改为 string）。
   * immersive() 被 supportsMaterial() 探针门控——r357 真机上 SegmentButton
   * 分段与多选 Chip 拿到 undefined、双双回落平板默认底（录屏实证），头号嫌疑
   * 是 isImmersiveMaterialSupported() 在 Mate 80 Pro 上误报 false。本方法跳过
   * 探针直接构造，构造参数与 immersive() 完全相同（interactive + 主题分色
   * 流光 + applyShadow）；构造若抛错退到最小参数 {style} 再试（该兜底分支无
   * interactive、无光效，不在分色口径内，保持原样），诊断构建宁可样式弱些
   * 也要交出实例。仅供分段 / Chip 这类「材质默认生效」的具名组件诊断用。 */
  private static immersiveUngatedCache: Map<string, uiMaterial.ImmersiveMaterial> =
    new Map<string, uiMaterial.ImmersiveMaterial>();

  static immersiveUngated(style: uiMaterial.ImmersiveStyle): uiMaterial.ImmersiveMaterial {
    if (style === Theme.styleOf(Theme.materialStrength())) {
      return Theme.barMaterial(); // r825 当前档位复用底栏实例
    }
    const key: string = `${style as number}|${Theme.isDark() ? 'd' : 'l'}`;
    const cached: uiMaterial.ImmersiveMaterial | undefined = Theme.immersiveUngatedCache.get(key);
    if (cached !== undefined) {
      return cached;
    }
    let made: uiMaterial.ImmersiveMaterial;
    try {
      made = new uiMaterial.ImmersiveMaterial({
        style: style,
        interactive: true,
        lightEffect: { color: Theme.lightEffectColor() },
        applyShadow: false // r820 与浏览器底栏统一无阴影
      });
    } catch (e) {
      made = new uiMaterial.ImmersiveMaterial({ style: style });
    }
    Theme.immersiveUngatedCache.set(key, made);
    return made;
  }

  /** 改了厚度后清缓存（设置页调用；不清也能用，只是旧档位的实例会留着） */
  static clearMaterialCache(): void {
    Theme.materialCache.clear();
    Theme.immersiveCache.clear();
    Theme.immersiveUngatedCache.clear();
    Theme.barMaterialCache.clear();
  }

  /**
   * 运行期诊断：设备支不支持、系统算力档位、当前用的厚度。
   * 真机上“看不见玻璃效果”时先看设置页这一行。
   */
  static materialDiagnostic(): string {
    const strength: string = Theme.materialStrengthLabel();
    if (!Theme.supportsMaterial()) {
      return '沉浸光感：设备/系统不支持（当前走自绘磨砂玻璃，厚度设置无效）';
    }
    const level: number = Theme.materialLevelValue();
    const levelName: string = level === 0 ? 'EXQUISITE（高算力）' : (level === 1 ? 'GENTLE（中算力）' : (level === 2 ? 'SMOOTH（低算力）' : `未知(${level})`));
    // 官方 FAQ：沉浸光感只在 Navigation/NavDestination 标题栏、或 barPosition=End 的底部 TabBar、
    // 以及弹窗/Select/Slider/Toggle 里渲染；普通内容区按钮即使设了 systemMaterial 也不会出材质，
    // 内容区按钮的玻璃感靠 backgroundBlurStyle + 半透明底色。
    const range: string = '内容区按钮不在生效范围（仅标题栏、底部页签栏、弹窗生效）';
    return `沉浸光感：设备档位 ${levelName} · ${range} → 当前厚度 ${strength}`;
  }

  /**
   * 弹窗玻璃底色：半透明，配合 .backgroundBlurStyle(BlurStyle.COMPONENT_ULTRA_THICK) 一起用。
   * 真机上材质生效时（API 26，见 material()），系统会把 backgroundColor 置透明、背景由材质接管；
   * 这层底色只是低算力设备/旧系统的兜底。
   */
  /** r827 弹窗行卡底色（用户定，推翻 r769 白色行卡定版）：与弹窗按钮
   * dialogBtnBg/更多菜单格子同值半透明白（浅 45% 白/深 8% 白），候选行、
   * 抓取行、字幕行、站点设置行、文件配置卡全仓共用本工厂一处改齐，
   * 透出弹窗材质+模糊背板，不再与下方按钮两种颜色。已选无蓝底口径不变。 */
  static rowBg(): string {
    return Theme.menuCellBg();
  }

  /** r819：菜单格底（浏览器更多菜单等）半透明白，透出弹窗外壳材质；r827 起弹窗行卡/按钮同此值 */
  static menuCellBg(): string {
    return Theme.isDark() ? 'rgba(255,255,255,0.08)' : 'rgba(255,255,255,0.45)';
  }

  /** r819：分段轨道材质——无门控必交实例（探针误报不再回落平板底），档位跟设置厚度走，与底栏同口径 */
  static segmentMaterial(): uiMaterial.ImmersiveMaterial {
    return Theme.barMaterial(); // r825 与底栏同一缓存实例，不再另造同参数材质
  }

  static selectedRowBg(): string {
    return Theme.isDark() ? 'rgba(10,132,255,0.24)' : 'rgba(0,122,255,0.14)';
  }

  static glass(): string {
    // 内容区不满足“材质生效范围”（只有 Navigation 标题栏 / 底部 Tabs 栏才渲染材质），
    // 所以玻璃观感只能靠这层底色 + 描边 + 投影，厚度开关改成调它们的浓淡。
    const level: string = Theme.materialStrength();
    const alpha: number = Theme.isDark() ? (level === 'thin' ? 0.36 : (level === 'regular' ? 0.44 : 0.52)) : (level === 'thin' ? 0.28 : (level === 'regular' ? 0.36 : 0.45)); // r818：厚档 0.72→0.45 去白雾
    return Theme.isDark() ? `rgba(28, 28, 30, ${alpha})` : `rgba(255, 255, 255, ${alpha})`;
  }

  /** r818：无效果占位——真材质宿主条件式关掉回落 effect 时用（半径 0、
   * 饱和/亮度 1、透明染色），避免与 systemMaterial 叠加。 */
  static noEffect(): BackgroundEffectOptions {
    return { radius: 0, saturation: 1, brightness: 1, color: 'rgba(0, 0, 0, 0)' };
  }

  /** r818：输入框半透明底——替纯色 #F2F3F5/#262629 平灰，透出弹窗/页底
   * 材质；alpha 保文字对比（浅白 55%、深灰 55%）。 */
  static inputBg(): string {
    return Theme.isDark() ? 'rgba(38, 38, 41, 0.45)' : 'rgba(255, 255, 255, 0.38)'; // r819 降透明透出弹窗/页底材质
  }

  /**
   * r419：多选胶囊专用的 backgroundEffect 高级配方（替代平模糊 BlurStyle.Thin）：
   * 模糊半径 + 饱和度 + 亮度 + 染色 + adaptiveColor（AVERAGE 取背景平均色混合），
   * 让玻璃能透出并提鲜底下内容的颜色，尽量贴近沉浸光感的通透感。数值按沉浸
   * 光感厚度三档标定（首版）：薄 radius 12、saturation 1.25、brightness 1.02、
   * 染色 α 0.35；中 20、1.5、1.05、0.45；厚 30、1.8、1.08、0.55。染色写法与
   * glass() 同口径（浅色白、深色 28,28,30）。注意：设了 systemMaterial 的组件
   * 由材质接管、backgroundEffect 不生效，本配方只用于无 systemMaterial 的
   * 自绘表面。BackgroundEffectOptions 与 AdaptiveColor 均为 ArkUI 全局类型。
   */
  static glassEffect(): BackgroundEffectOptions {
    const level: string = Theme.materialStrength();
    const radius: number = level === 'thin' ? 10 : (level === 'regular' ? 16 : 22); // r818 提鲜配方
    const saturation: number = level === 'thin' ? 1.45 : (level === 'regular' ? 1.55 : 1.65);
    const brightness: number = level === 'thin' ? 1.04 : (level === 'regular' ? 1.05 : 1.06);
    const alpha: number = Theme.isDark() ? (level === 'thin' ? 0.30 : (level === 'regular' ? 0.38 : 0.46)) : (level === 'thin' ? 0.22 : (level === 'regular' ? 0.30 : 0.38));
    const color: string = Theme.isDark() ? `rgba(28, 28, 30, ${alpha})` : `rgba(255, 255, 255, ${alpha})`;
    return {
      radius: radius,
      saturation: saturation,
      brightness: brightness,
      color: color,
      adaptiveColor: AdaptiveColor.AVERAGE
    };
  }

  /** 玻璃面板的细描边（深色用轻微白边，浅色用极淡黑边） */
  static glassBorder(): string {
    // 玻璃片的边缘要能看出"一片"的轮廓；越厚描边越明显
    const level: string = Theme.materialStrength();
    const alpha: number = level === 'thin' ? 0.10 : (level === 'regular' ? 0.14 : 0.18); // r818 描边减淡
    return Theme.isDark() ? `rgba(255, 255, 255, ${alpha})` : `rgba(0, 0, 0, ${alpha})`;
  }

  /** 下拉按钮 / 下拉菜单的可见描边（r274：用户说按钮没有边框，照系统侧栏材质页的白底描边按钮）。
   * 不跟玻璃厚度走——厚度设"薄"时 glassBorder 只有 0.12 几乎看不见；这里固定实灰，浅色 #C7C7CC、深色半透明白，白底和浅灰卡上都看得见。 */
  static controlBorder(): string {
    return Theme.isDark() ? 'rgba(255, 255, 255, 0.30)' : '#C7C7CC';
  }
}
