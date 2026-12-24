/**
 * 沉浸式显示（原创实现）
 * 对应鸿蒙 API 26 的沉浸式窗口：内容延伸到状态栏下方，状态栏透明，
 * 状态栏图标颜色跟当前主题走（深色主题用亮色图标，浅色主题用深色图标）。
 *
 * 注意：setWindowLayoutFullScreen(true) 之后安全区顶部就是 0，页面会直接顶到屏幕最上方，
 * 必须自己量出状态栏高度、各页面根部留出这段空白，否则标题和按钮会被状态栏盖住
 * （3.1.13 的教训）。量法：Window.getWindowAvoidArea(TYPE_SYSTEM).topRect.height（px → vp）。
 * 量不到或高度为 0 时退回普通布局（系统自己留出状态栏），状态栏改刷成和页面背景一样的颜色，
 * 看起来仍然是连贯的，绝不让内容顶上去重叠。
 */
import window from '@ohos.window';
import common from '@ohos.app.ability.common';
import { SettingsStore } from './SettingsStore';
import { Theme } from './Theme';
import { logWarn } from '../utils/Logger';

/** 避让区高度（vp）：顶部状态栏 + 底部手势条/导航栏 */
export interface AvoidAreaSize {
  top: number;
  bottom: number;
}

export class Immersive {
  /** 状态栏高度（vp）：沉浸式开时各页面根部要留出的顶部空白；普通布局或量不到时为 0 */
  static statusBarHeightVp: number = 0;
  /** 导航栏/手势条高度（vp）：沉浸式开时各页面根部要留出的底部空白；普通布局或量不到时为 0 */
  static navBarHeightVp: number = 0;
  /** 底部两个候选类型各自量到的高度（vp），供关于页诊断显示；不支持的类型量出来是 0 */
  static navSystemVp: number = 0;
  static navIndicatorVp: number = 0;
  /** 底部实际采用的来源：'导航指示' | '三键栏' | '兜底28' | '无' */
  static navSource: string = '无';
  /** avoidAreaChange 回调（存下来，解绑时用） */
  private static avoidAreaCallback: (() => void) | null = null;
  /** 实际生效的全屏状态（量不到退回普通布局/关闭沉浸时为 false，避让区监听据此清零） */
  private static immersiveActive: boolean = false;

  /** 把避让区高度写进 AppStorage（各页面用 @StorageProp 读，横竖屏切换自动刷新）；静态字段同步保留 */
  static syncToAppStorage(topVp: number, bottomVp: number): void {
    AppStorage.setOrCreate('topInsetVp', topVp);
    AppStorage.setOrCreate('bottomInsetVp', bottomVp);
  }

  /** 状态栏图标是否用白色：深色主题 或 网页深色模式开时为 true（网页深了，时间/电池图标也要反白才看得清） */
  static isStatusBarIconWhite(): boolean {
    return Theme.isDark() || SettingsStore.getInstance().webDarkMode;
  }

  /** 同步状态栏图标反色：只改 statusBarContentColor，不动状态栏/导航栏透明度。浏览器页每次出现时调一次（设置里改了网页深色模式，回来就生效）。 */
  static async syncStatusBarIconColor(context: common.Context): Promise<void> {
    try {
      const win: window.Window = await window.getLastWindow(context);
      await win.setWindowSystemBarProperties({
        statusBarContentColor: Immersive.isStatusBarIconWhite() ? '#FFFFFF' : '#000000',
        navigationBarContentColor: Immersive.isStatusBarIconWhite() ? '#FFFFFF' : '#000000' // r885 云测UX导航栏适配
      });
    } catch (e) {
      logWarn(`同步状态栏图标颜色失败: ${(e as Error).message}`);
    }
  }

  /** 浏览器页同步状态栏图标反色：状态栏盖在网页上，只按网页深浅反色，不按系统主题。
   * 系统深色 + 网页浅色时，时间/电池图标要是黑色才看得清；网页深色时才变白。
   * 传了 isPageDark 就用检测到的网页实际深浅（JS 亮度上报），不传则用网页深色模式开关。 */
  static async syncStatusBarIconColorForWebPage(context: common.Context, isPageDark?: boolean): Promise<void> {
    try {
      const win: window.Window = await window.getLastWindow(context);
      const dark: boolean = isPageDark ?? SettingsStore.getInstance().webDarkMode;
      await win.setWindowSystemBarProperties({
        statusBarContentColor: dark ? '#FFFFFF' : '#000000',
        navigationBarContentColor: dark ? '#FFFFFF' : '#000000' // r885
      });
    } catch (e) {
      logWarn(`同步状态栏图标颜色失败: ${(e as Error).message}`);
    }
  }

  /** 监听避让区变化（横竖屏/折叠/分屏切换）：重算后写 AppStorage，各页面自动刷新 */
  static async startAvoidAreaListener(context: common.Context): Promise<void> {
    try {
      const win: window.Window = await window.getLastWindow(context);
      if (Immersive.avoidAreaCallback) {
        return; // 已监听过，不重复注册
      }
      Immersive.avoidAreaCallback = () => {
        if (!Immersive.immersiveActive) {
          Immersive.statusBarHeightVp = 0;
          Immersive.navBarHeightVp = 0;
          Immersive.syncToAppStorage(0, 0);
          return;
        }
        Immersive.measureAvoidArea(context).then((r: AvoidAreaSize) => {
          if (!Immersive.immersiveActive) {
            Immersive.statusBarHeightVp = 0;
            Immersive.navBarHeightVp = 0;
            Immersive.syncToAppStorage(0, 0);
            return;
          }
          Immersive.statusBarHeightVp = r.top;
          Immersive.navBarHeightVp = r.bottom;
          Immersive.syncToAppStorage(r.top, r.bottom);
        }).catch(() => {
          // 忽略
        });
      };
      win.on('avoidAreaChange', Immersive.avoidAreaCallback);
    } catch (e) {
      logWarn(`监听避让区变化失败: ${(e as Error).message}`);
    }
  }

  /** 取消避让区监听 */
  static async stopAvoidAreaListener(context: common.Context): Promise<void> {
    try {
      if (!Immersive.avoidAreaCallback) {
        return;
      }
      const win: window.Window = await window.getLastWindow(context);
      win.off('avoidAreaChange', Immersive.avoidAreaCallback);
      Immersive.avoidAreaCallback = null;
    } catch (e) {
      logWarn(`取消避让区监听失败: ${(e as Error).message}`);
    }
  }

  /** 按当前设置（沉浸式开关 + 主题）应用一次 */
  static async applyCurrent(context: common.Context): Promise<void> {
    const s: SettingsStore = SettingsStore.getInstance();
    await Immersive.apply(context, s.immersive);
  }

  /** 打开/关闭沉浸式，并把状态栏图标颜色设成跟主题匹配 */
  static async apply(context: common.Context, enabled: boolean): Promise<void> {
    try {
      const win: window.Window = await window.getLastWindow(context);
      let fullScreen: boolean = enabled;
      await win.setWindowLayoutFullScreen(fullScreen);
      // 量一下状态栏占多高（px → vp），各页面根部留出这段空白
      let heightVp = 0;
      let navVp = 0;
      let sysNavVp = 0;
      let indVp = 0;
      let navSrc = '无';
      if (fullScreen) {
        try {
          const area = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
          heightVp = px2vp(area.topRect.height);
          // 底部也要量：全屏时窗口会伸到导航栏/手势条下面，不留白底部按钮就被盖住（3.1.18 的教训）
          sysNavVp = px2vp(area.bottomRect.height);
          // 注意：TYPE_SYSTEM 的 bottom 是“三键导航栏”的高度。手势导航的手机没有三键栏，
          // 量出来是 0（3.1.21 的教训：3.1.18 的留白在真机上就是 0，所以按钮还重叠）。
          // 手势条（小横条）要取 TYPE_NAVIGATION_INDICATOR.bottomRect（API 参考核实）。
          // TYPE_FLOAT_NAVIGATION 是三键导航区域，不调 setFloatNavigationAvoidAreaEnabled()
          // 就返回空，不用它。优先级：导航指示 > 三键栏；指示器本体只有十几 vp，底部安全区至少按 28vp 计。
          try {
            indVp = px2vp(win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR).bottomRect.height);
          } catch (e) {
            logWarn(`量导航指示高度失败: ${(e as Error).message}`);
          }
          if (indVp > 0) {
            navVp = Math.max(indVp, 28);
            navSrc = '导航指示';
          } else if (sysNavVp > 0) {
            navVp = Math.max(sysNavVp, 28);
            navSrc = '三键栏';
          } else {
            navVp = 28;
            navSrc = '兜底28';
          }
        } catch (e) {
          logWarn(`量状态栏/导航栏高度失败: ${(e as Error).message}`);
        }
        if (heightVp <= 0) {
          // 量不到就退回普通布局，系统自己留出状态栏
          fullScreen = false;
          await win.setWindowLayoutFullScreen(false);
          heightVp = 0;
          navVp = 0;
          navSrc = '无';
        }
      }
      Immersive.statusBarHeightVp = heightVp;
      Immersive.navBarHeightVp = navVp;
      Immersive.navSystemVp = sysNavVp;
      Immersive.navIndicatorVp = indVp;
      Immersive.navSource = navSrc;
      Immersive.immersiveActive = fullScreen;
      // 写进 AppStorage：各页面用 @StorageProp('topInsetVp'/'bottomInsetVp') 读，横竖屏切换自动刷新
      Immersive.syncToAppStorage(heightVp, navVp);
      // 状态栏/导航栏背景必须全透明：实色会盖住伸到状态栏下面的网页（Google 标志顶部被截断的根因）。
      // 注意：透明色下系统会叠一层默认灰罩（#66000000，保证图标可读），这是鸿蒙沉浸式的标准做法；
      // 浏览器页另有状态栏护盾（COMPONENT_ULTRA_THIN 磨砂）保证时间/信号可读。
      // 图标颜色直接用 statusBarContentColor（设了它 isStatusBarLightIcon 就失效）：深色主题或网页深色模式开时 #FFFFFF（白图标），否则 #000000（黑图标）
      await win.setWindowSystemBarProperties({
        statusBarColor: '#00000000',
        navigationBarColor: '#00000000',
        statusBarContentColor: Immersive.isStatusBarIconWhite() ? '#FFFFFF' : '#000000',
        navigationBarContentColor: Immersive.isStatusBarIconWhite() ? '#FFFFFF' : '#000000' // r885 云测UX导航栏适配
      });
    } catch (e) {
      Immersive.immersiveActive = false;
      logWarn(`沉浸式设置失败: ${(e as Error).message}`);
    }
  }

  /**
   * 按官方文档做法量避让区：在页面 aboutToAppear 里调（窗口已布局，这时量才准），返回 { top, bottom }（vp）。
   * 顶部 = TYPE_SYSTEM.topRect（状态栏）；底部取手势指示器（TYPE_NAVIGATION_INDICATOR，px2vp），至少按 28vp 计。
   * 调用方把结果存到 @State，触发重渲染后根部留白才生效。
   */
  static async measureAvoidArea(context: common.Context): Promise<AvoidAreaSize> {
    try {
      const win: window.Window = await window.getLastWindow(context);
      const top: number = px2vp(win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM).topRect.height);
      const sysNav: number =
        px2vp(win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM).bottomRect.height);
      let ind = 0;
      try {
        ind = px2vp(win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR).bottomRect.height);
      } catch (e) {
      }
      // 底部取手势指示器（TYPE_NAVIGATION_INDICATOR，px2vp）；手势模式下 TYPE_SYSTEM 底部常为 0，不能用它。
      // 指示器本体只有十几 vp，底部安全区至少按 28vp 计（小横条 + 手势区），否则胶囊会贴上去。
      const bottom: number = Math.max(ind, sysNav, 28);
      return { top, bottom };
    } catch (e) {
      logWarn(`量避让区失败: ${(e as Error).message}`);
      return { top: 0, bottom: 20 };
    }
  }

  /**
   * 浏览器页专用：沉浸开时把状态栏/导航栏改成透明，网页从状态栏/手势条下面透出来
   * （状态栏图标浮在网页上，这才是看得见的沉浸效果）；离开浏览器时恢复实色
   * （其他页面是纯色背景，实色才干净，不会发灰——3.1.15 的教训）。
   * 注意：透明色下系统会叠一层默认灰罩（保证图标可读），这是鸿蒙沉浸式的标准做法。
   */
  static async setBarTransparent(context: common.Context, transparent: boolean): Promise<void> {
    try {
      const win: window.Window = await window.getLastWindow(context);
      const color: string = transparent ? '#00000000' : Theme.background();
      await win.setWindowSystemBarProperties({
        statusBarColor: color,
        navigationBarColor: color,
        statusBarContentColor: Immersive.isStatusBarIconWhite() ? '#FFFFFF' : '#000000',
        navigationBarContentColor: Immersive.isStatusBarIconWhite() ? '#FFFFFF' : '#000000' // r885 云测UX导航栏适配
      });
    } catch (e) {
      logWarn(`设置状态栏透明失败: ${(e as Error).message}`);
    }
  }
}
