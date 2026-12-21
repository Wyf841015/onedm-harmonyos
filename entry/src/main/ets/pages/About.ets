/**
 * 关于页（原创实现）
 * 对应原 1DM 的版本检查（CheckAppVersion）+ 关于：显示当前版本、功能说明、
 * 鸿蒙上做不了的功能清单（磁贴/开机自启/Firebase/悬浮窗/DRM/MEGA 等），
 * 以及“检查更新”说明（本移植版由助手提供更新，没有应用内更新服务器）。
 */
import { uiMaterial } from '@kit.ArkUI';
import { bundleManager } from '@kit.AbilityKit';
import { Theme } from '../services/Theme';
import { PageScrollers } from '../services/PageScrollers';
import { Immersive } from '../services/Immersive';
import { SettingsStore } from '../services/SettingsStore';
import { NavStore } from '../services/NavStore';

/** r288 A6：本页是 HdsNavigation 的目标页（标题栏由宿主的原生标题栏提供，
 * 返回走导航栈的原生返回，不再是 @Entry 路由页，也不再自带标题行/边缘滑动返回） */
@Component
export struct About {
  @StorageProp('topInsetVp') topInsetVp: number = 48;
  /** r751：版本号进页时读一次存状态（build 内不再反复调 bundleManager） */
  @State versionText: string = '';

  aboutToAppear(): void {
    this.versionText = this.appVersionText();
  }
  /** r625：运行时读应用自身版本（app.json5 的 versionName/versionCode），
   *  避免关于页写死版本号与构建版本脱节——每次升级只需 bump app.json5 + build-profile。 */
  private appVersionText(): string {
    try {
      const info = bundleManager.getBundleInfoForSelfSync(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
      return `${info.versionName}（versionCode ${info.versionCode}）`;
    } catch (e) {
      return '未知版本';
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

          Text('检查更新').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text()).margin({ top: 16 })
          Text(`本移植版没有内置更新服务器。当前版本 ${this.versionText}。新版本由助手提供，拿到新 .hap 后覆盖安装即可升级（数据不丢）。`).fontSize(14).fontColor(Theme.text())

          Text('沉浸式诊断').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text()).margin({ top: 16 })
          Text(`开关：${SettingsStore.getInstance().immersive ? '开' : '关'}；状态栏 ${Math.round(Immersive.statusBarHeightVp)}vp`).fontSize(14).fontColor(Theme.text())
          Text(`材质状态：${this.materialStateText()}；设备支持沉浸材质：${uiMaterial.isImmersiveMaterialSupported() ? '是' : '否'}`).fontSize(14).fontColor(Theme.text())
          Text(`手势条实测：三键栏 ${Math.round(Immersive.navSystemVp)}vp；导航指示 ${Math.round(Immersive.navIndicatorVp)}vp`).fontSize(14).fontColor(Theme.text())
          Text(`实际采用：${Math.round(Immersive.navBarHeightVp)}vp（来源：${Immersive.navSource}）`).fontSize(14).fontColor(Theme.text())
          Text('白底网页（比如谷歌首页）本来就是白的，沉浸开和关看起来差不多；去 YouTube 这类带颜色顶栏的页面看，网页会从状态栏下面透出来。').fontSize(14).fontColor(Theme.muted())

          Text('鸿蒙上确实做不了的功能').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text()).margin({ top: 16 })
          Text('· 快捷设置磁贴 ×4：鸿蒙没有 QS Tile API').fontSize(14).fontColor(Theme.text())
          Text('· 开机自启：鸿蒙不给第三方应用开机广播，用“启动自动续传”代替').fontSize(14).fontColor(Theme.text())
          Text('· Firebase 推送：没有谷歌服务，改 Push Kit 需华为开发者账号与上架审核').fontSize(14).fontColor(Theme.text())
          Text('· 悬浮窗（下载进度浮窗）：鸿蒙不给第三方应用悬浮窗能力，改用通知栏进度通知').fontSize(14).fontColor(Theme.text())
          Text('· 代理：鸿蒙 Web 与下载跟随系统代理，无法按应用单独设代理；代理设置仅保存与展示').fontSize(14).fontColor(Theme.text())
          Text('· DRM 视频：需系统级 DRM 支持').fontSize(14).fontColor(Theme.text())
          Text('· MEGA 文件夹下载：需实现 MEGA API 与加密协议，工作量大，暂未做').fontSize(14).fontColor(Theme.text())
          Text('· 退出应用后继续下载：应用被杀后进程内下载即停；后台任务保活正在完善').fontSize(14).fontColor(Theme.text())
          Text('· 语言：本移植版只有中文，原版多语种未做').fontSize(14).fontColor(Theme.text())

          Text('说明').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text()).margin({ top: 16 })
          Text('本应用是学习与个人使用目的的原创重实现，包名、图标均为原创，未复制原应用代码、名称、图标与资源。原 APK 疑似二次打包，传播前请自行确认来源与权利。').fontSize(14).fontColor(Theme.muted())

          Button('开源许可').border({ width: 1, color: Theme.controlBorder() }).height(40).borderRadius(20).padding({ left: 18, right: 18 }).fontSize(13).onClick(() => {
            NavStore.push('Licenses');
          }).systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)
            .margin({ top: 20 })
        }.padding(16).alignItems(HorizontalAlign.Start).width('100%')
      }.layoutWeight(1).width('100%')
    }.padding({ bottom: Immersive.navBarHeightVp + 24 }).width('100%').height('100%').backgroundColor(Theme.background())
  }
}
