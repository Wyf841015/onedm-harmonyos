/**
 * 关于页（原创实现）
 * 对应原 1DM 的版本检查（CheckAppVersion）+ 关于：显示当前版本、功能说明、
 * 鸿蒙上做不了的功能清单（磁贴/开机自启/Firebase/悬浮窗/DRM/MEGA 等）。
 * r929：手动「检查更新」——点按才拉解析服务器 GET /version（Bearer
 * 令牌，复用 SettingsStore 服务器设置）与当前 versionCode 比较；
 * 只提示新版与下载链接（可复制/浏览器打开），不自动下载安装，
 * 启动时不静默检查、不弹窗打扰。
 */
import { uiMaterial } from '@kit.ArkUI';
import { bundleManager } from '@kit.AbilityKit';
import promptAction from '@ohos.promptAction';
import pasteboard from '@ohos.pasteboard';
import common from '@ohos.app.ability.common';
import util from '@ohos.util';
import { Theme } from '../services/Theme';
import { PageScrollers } from '../services/PageScrollers';
import { Immersive } from '../services/Immersive';
import { SettingsStore } from '../services/SettingsStore';
import { NavStore } from '../services/NavStore';
import { HttpClient, RawHttpResponse } from '../utils/HttpClient';
import { logInfo, logWarn } from '../utils/Logger';

/** r288 A6：本页是 HdsNavigation 的目标页（标题栏由宿主的原生标题栏提供，
 * 返回走导航栈的原生返回，不再是 @Entry 路由页，也不再自带标题行/边缘滑动返回） */
@Component
export struct About {
  @StorageProp('topInsetVp') topInsetVp: number = 48;
  /** r751：版本号进页时读一次存状态（build 内不再反复调 bundleManager） */
  @State versionText: string = '';
  /** r929：当前 versionCode（检查更新比较基准，读不到为 0） */
  @State versionCode: number = 0;
  /** r929：检查更新进行中（防连点重复拉取） */
  @State checkingUpdate: boolean = false;
  /** r929：查到新版时内联展示（版本号/说明/下载链接/是否强制） */
  @State hasUpdate: boolean = false;
  @State updateVersion: string = '';
  @State updateNotes: string = '';
  @State updateDownloadUrl: string = '';
  @State updateForce: boolean = false;

  aboutToAppear(): void {
    this.loadVersion();
  }
  /** r625：运行时读应用自身版本（app.json5 的 versionName/versionCode），
   *  避免关于页写死版本号与构建版本脱节——每次升级只需 bump app.json5 + build-profile。 */
  private loadVersion(): void {
    try {
      const info = bundleManager.getBundleInfoForSelfSync(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
      this.versionCode = info.versionCode;
      this.versionText = `${info.versionName}（versionCode ${info.versionCode}）`;
    } catch (e) {
      this.versionCode = 0;
      this.versionText = '未知版本';
    }
  }

  /**
   * r929：手动检查更新入口（仅点按触发，不做启动静默检查/弹窗）。
   * 拉解析服务器 /version 与当前 versionCode 比较：有新版内联展示
   * 版本号+notes+下载链接（复制/浏览器打开二选一，不自动下载安装），
   * 无新版 toast「已是最新版本」，未配置/失败 toast 检查失败。
   * 令牌只进 Authorization 头，不进日志。
   */
  private checkUpdate(): void {
    if (this.checkingUpdate) {
      return;
    }
    this.doCheckUpdate().catch((): void => {
      this.checkingUpdate = false;
      promptAction.showToast({ message: '检查更新失败，请稍后重试' });
    });
  }

  private async doCheckUpdate(): Promise<void> {
    const settings: SettingsStore = SettingsStore.getInstance();
    const base: string = settings.parseServerBase();
    if (base.length === 0) {
      promptAction.showToast({ message: '检查更新失败：更新服务未配置' }); // r949：不露出解析服务器
      return;
    }
    if (this.versionCode <= 0) {
      promptAction.showToast({ message: '检查更新失败：读不到当前版本' });
      return;
    }
    this.checkingUpdate = true;
    this.hasUpdate = false;
    let timerId: number = -1;
    const cap: Promise<null> = new Promise<null>((resolve: (v: null) => void) => {
      timerId = setTimeout(() => resolve(null), 15000);
    });
    let resp: RawHttpResponse | null = null;
    try {
      resp = await Promise.race([
        HttpClient.fetchRaw(`${base}/version`, 'GET', {
          'Accept': 'application/json',
          'Authorization': `Bearer ${settings.wxsphServerToken.trim()}`
        }, '', 0),
        cap
      ]);
    } catch (e) {
      logWarn('[r929] version check ok=false network');
      promptAction.showToast({ message: '检查更新失败，请稍后重试' });
      return;
    } finally {
      if (timerId !== -1) {
        clearTimeout(timerId);
      }
      this.checkingUpdate = false;
    }
    if (resp === null || resp.code !== 200) {
      logWarn(`[r929] version check ok=false http=${resp === null ? 'timeout' : resp.code}`);
      promptAction.showToast({ message: '检查更新失败，请稍后重试' });
      return;
    }
    let root: Record<string, Object> | null = null;
    try {
      const text: string =
        new util.TextDecoder().decodeToString(new Uint8Array(resp.body));
      const parsed: Object = JSON.parse(text) as Object;
      if (typeof parsed === 'object' && parsed !== null && !Array.isArray(parsed)) {
        root = parsed as Record<string, Object>;
      }
    } catch (e) {
      root = null;
    }
    const latestCode: number = root === null ? 0 : About.numField(root, 'versionCode');
    if (root === null || root['ok'] !== true || latestCode <= 0) {
      logWarn('[r929] version check ok=false bad-response');
      promptAction.showToast({ message: '检查更新失败，请稍后重试' });
      return;
    }
    logInfo(`[r929] version check current=${this.versionCode} ` +
      `latest=${latestCode} hasUpdate=${latestCode > this.versionCode}`);
    if (latestCode <= this.versionCode) {
      promptAction.showToast({ message: '已是最新版本' });
      return;
    }
    const downloadUrl: string = About.strField(root, 'downloadUrl').trim();
    const latestVersion: string = About.strField(root, 'latestVersion').trim();
    this.updateVersion = latestVersion.length > 0 ? latestVersion :
      `versionCode ${latestCode}`;
    this.updateNotes = About.strField(root, 'notes').trim();
    // 下载链接只认 http(s)，异常值不展示打开/复制入口
    this.updateDownloadUrl =
      (downloadUrl.startsWith('https://') || downloadUrl.startsWith('http://')) ?
        downloadUrl : '';
    this.updateForce = root['force'] === true;
    this.hasUpdate = true;
  }

  private static strField(rec: Record<string, Object>, key: string): string {
    const v: Object = rec[key];
    return typeof v === 'string' ? v as string : '';
  }

  private static numField(rec: Record<string, Object>, key: string): number {
    const v: Object = rec[key];
    if (typeof v === 'number' && Number.isFinite(v as number)) {
      return v as number;
    }
    if (typeof v === 'string') {
      const n: number = parseFloat(v as string);
      return Number.isFinite(n) ? n : 0;
    }
    return 0;
  }

  /** 复制新版下载链接（同设置页交流群复制口径） */
  private copyUpdateUrl(): void {
    const url: string = this.updateDownloadUrl;
    if (url.length === 0) {
      return;
    }
    const data: pasteboard.PasteData =
      pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, url);
    pasteboard.getSystemPasteboard().setData(data).then((): void => {
      promptAction.showToast({ message: '下载链接已复制' });
    }).catch((): void => {
      promptAction.showToast({ message: '复制失败，请重试' });
    });
  }

  /** 在系统浏览器打开新版下载链接（同 DriveBrowser 授权链接口径） */
  private openUpdateUrl(): void {
    const url: string = this.updateDownloadUrl;
    if (url.length === 0) {
      return;
    }
    const showOpenFailed = (): void => {
      promptAction.showToast({ message: '打开浏览器失败，请复制下载链接手动打开' });
    };
    try {
      const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
      ctx.startAbility({
        action: 'ohos.want.action.viewData',
        entities: ['entity.system.browsable'],
        uri: url
      }).catch((): void => {
        showOpenFailed();
      });
    } catch (e) {
      showOpenFailed();
    }
  }
  /** 运行时读当前全局沉浸光感状态（getMaterialInfo().state）：ENABLE=全开 / DEFAULT=默认 / DISABLE=关闭 */
  private materialStateText(): string {
    try {
      const state: uiMaterial.MaterialState = uiMaterial.getMaterialInfo().state;
      if (state === uiMaterial.MaterialState.ENABLE) {
        return '全开(ENABLE)';
      }
      if (state === uiMaterial.MaterialState.DISABLE) {
        return '关闭(DISABLE)';
      }
      return '默认(DEFAULT)';
    } catch (e) {
      return '读不到';
    }
  }

  build(): void {
    Column() {
      Scroll(PageScrollers.about) {
        Column() {
          // r423：栏高占位（topInsetVp + 56，宿主标题栏改渐变模糊后内容从 y=0 铺起，见 MainTabs）
          Column().width('100%').height(this.topInsetVp + 56)
          Text('1DM（鸿蒙移植版）').fontSize(20).fontWeight(FontWeight.Bold).fontColor(Theme.text())
          Text(`版本 ${this.versionText}`).fontSize(14).fontColor(Theme.muted())
          Text('目标：HarmonyOS 7.0（API 26）').fontSize(14).fontColor(Theme.muted())
          Text('原版：1DM+ 18.2（除 BitTorrent 外，核心功能 1:1 还原）').fontSize(14).fontColor(Theme.text()).margin({ top: 12 })

          Text('版本与更新').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text()).margin({ top: 16 })
          Text(`当前版本 ${this.versionText}。点「检查更新」查询新版；拿到新 .hap 后覆盖安装即可升级（数据不丢），不会自动下载安装。`).fontSize(14).fontColor(Theme.text())
          Button(this.checkingUpdate ? '检查中…' : '检查更新').border({ width: 1, color: Theme.controlBorder() }).height(40).borderRadius(20).padding({ left: 18, right: 18 }).fontSize(13).onClick(() => {
            this.checkUpdate();
          })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundEffect(Theme.glassEffect())
            .margin({ top: 12 })
          if (this.hasUpdate) {
            Column({ space: 6 }) {
              Text(`发现新版本 ${this.updateVersion}${this.updateForce ? '（强制更新）' : ''}`).fontSize(15).fontWeight(FontWeight.Bold).fontColor(Theme.text())
              if (this.updateNotes.length > 0) {
                Text(this.updateNotes).fontSize(14).fontColor(Theme.text())
              }
              if (this.updateDownloadUrl.length > 0) {
                Text(this.updateDownloadUrl).fontSize(12).fontColor(Theme.muted())
                Row({ space: 8 }) {
                  Button('复制下载链接').border({ width: 1, color: Theme.controlBorder() }).height(40).borderRadius(20).padding({ left: 18, right: 18 }).fontSize(13).onClick(() => {
                    this.copyUpdateUrl();
                  }).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundEffect(Theme.glassEffect())
                  Button('在浏览器打开').border({ width: 1, color: Theme.controlBorder() }).height(40).borderRadius(20).padding({ left: 18, right: 18 }).fontSize(13).onClick(() => {
                    this.openUpdateUrl();
                  }).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundEffect(Theme.glassEffect())
                }.margin({ top: 4 })
              }
            }.width('100%').padding(12).borderRadius(16).backgroundColor(Theme.rowBg())
              .alignItems(HorizontalAlign.Start).margin({ top: 12 })
          }

          Text('平台限制').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text()).margin({ top: 16 })
          Text('· 快捷设置磁贴 ×4：鸿蒙没有 QS Tile API').fontSize(14).fontColor(Theme.text())
          Text('· 开机自启：鸿蒙不给第三方应用开机广播，用“启动自动续传”代替').fontSize(14).fontColor(Theme.text())
          Text('· Firebase 推送：没有谷歌服务，改 Push Kit 需华为开发者账号与上架审核').fontSize(14).fontColor(Theme.text())
          Text('· 悬浮窗（下载进度浮窗）：鸿蒙不给第三方应用悬浮窗能力，改用通知栏进度通知').fontSize(14).fontColor(Theme.text())
          Text('· 代理：鸿蒙 Web 与下载跟随系统代理，无法按应用单独设代理；代理设置仅保存与展示').fontSize(14).fontColor(Theme.text())
          Text('· DRM 视频：需系统级 DRM 支持').fontSize(14).fontColor(Theme.text())
          Text('· MEGA 文件夹下载：需实现 MEGA API 与加密协议，工作量大，暂未做').fontSize(14).fontColor(Theme.text())
          Text('· 退出应用后继续下载：应用被杀后进程内下载即停；后台任务保活正在完善').fontSize(14).fontColor(Theme.text())
          Text('· 语言：本移植版只有中文，原版多语种未做').fontSize(14).fontColor(Theme.text())

          Text('说明与许可').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text()).margin({ top: 16 })
          Text('本应用是学习与个人使用目的的原创重实现，包名、图标均为原创，未复制原应用代码、名称、图标与资源。原 APK 疑似二次打包，传播前请自行确认来源与权利。').fontSize(14).fontColor(Theme.muted())

          Text('显示诊断').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text()).margin({ top: 16 })
          Text(`开关：${SettingsStore.getInstance().immersive ? '开' : '关'}；状态栏 ${Math.round(Immersive.statusBarHeightVp)}vp`).fontSize(14).fontColor(Theme.text())
          Text(`材质状态：${this.materialStateText()}；设备支持沉浸材质：${uiMaterial.isImmersiveMaterialSupported() ? '是' : '否'}`).fontSize(14).fontColor(Theme.text())
          Text(`手势条实测：三键栏 ${Math.round(Immersive.navSystemVp)}vp；导航指示 ${Math.round(Immersive.navIndicatorVp)}vp`).fontSize(14).fontColor(Theme.text())
          Text(`实际采用：${Math.round(Immersive.navBarHeightVp)}vp（来源：${Immersive.navSource}）`).fontSize(14).fontColor(Theme.text())
          Text('白底网页（比如谷歌首页）本来就是白的，沉浸开和关看起来差不多；去 YouTube 这类带颜色顶栏的页面看，网页会从状态栏下面透出来。').fontSize(14).fontColor(Theme.muted())

          Button('开源许可').border({ width: 1, color: Theme.controlBorder() }).height(40).borderRadius(20).padding({ left: 18, right: 18 }).fontSize(13).onClick(() => {
            NavStore.push('Licenses');
          })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundEffect(Theme.glassEffect())
            .margin({ top: 20 })
        }.padding(16).alignItems(HorizontalAlign.Start).width('100%')
      }.layoutWeight(1).width('100%')
    }.padding({ bottom: 8 }) // r864 去底部灰色遮挡带.width('100%').height('100%').backgroundColor(Theme.background())
  }
}
