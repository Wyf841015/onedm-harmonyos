/**
 * 按站点设置列表页（原创实现）
 * 对应原 1DM 的 WebsiteSettingsListActivity：列出所有有单独设置的站点，
 * 点进去改（广告拦截/桌面模式/JavaScript/自定义 UA），或删除恢复全局。
 */
import promptAction from '@ohos.promptAction';
import { uiMaterial } from '@kit.ArkUI';
import { SiteSettingsStore, SiteSettings } from '../services/SiteSettingsStore';
import { Theme } from '../services/Theme';
import { Immersive } from '../services/Immersive';
import { PageScrollers } from '../services/PageScrollers';

@Component
export struct SiteSettingsList {
  @State sites: SiteSettings[] = [];
  private editDialogController: CustomDialogController | null = null;
  @StorageProp('topInsetVp') topInsetVp: number = 48;

  async aboutToAppear(): Promise<void> {
    await this.reload();
  }

  private async reload(): Promise<void> {
    this.sites = SiteSettingsStore.getInstance().getAll();
  }

  /**
   * 打开编辑弹窗：把当前值逐项传给弹窗做独立副本，弹窗里改的是副本，
   * 点遮罩取消不污染列表项；只有点保存才把新对象写回存储并刷新列表。
   */
  private openEditDialog(s: SiteSettings): void {
    this.editDialogController = new CustomDialogController({
      builder: SiteSettingsEditDialog({
        domain: s.domain,
        initialAdblock: s.adblock,
        initialDesktopMode: s.desktopMode,
        initialJavascript: s.javascript,
        initialPopupBlock: s.popupBlock,
        initialCaptureAudioVideo: s.captureAudioVideo,
        initialBlockWebsite: s.blockWebsite,
        initialForceZoom: s.forceZoom,
        initialForceTextSelection: s.forceTextSelection,
        initialForceContextMenu: s.forceContextMenu,
        initialSaveData: s.saveData,
        initialIgnoreSslErrors: s.ignoreSslErrors,
        initialDoNotTrack: s.doNotTrack,
        initialRemoveIdentifyingHeaders: s.removeIdentifyingHeaders,
        initialThirdPartyCookies: s.thirdPartyCookies,
        initialUserAgent: s.userAgent,
        onSave: async (settings: SiteSettings) => {
          await SiteSettingsStore.getInstance().set(settings.domain, settings);
          await this.reload();
          promptAction.showToast({ message: '已保存' });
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
      systemMaterial: Theme.materialOrFallback() // r819 统一弹窗档位/阴影跟设置
    });
    this.editDialogController.open();
  }

  build(): void {
    Column() {
      List({ space: 8, scroller: PageScrollers.siteSettings }) {
        // 栏高占位 + 说明行作 List 首部条目：滚动时说明行随列表滑走、
        // 条目钻到宿主标题栏下成为渐变模糊的作用面
        ListItem() {
          Column().width('100%').height(this.topInsetVp + 56)
        }.width('100%')
        ListItem() {
          Text('每个网站可以单独设广告拦截、桌面模式、JavaScript、UA，没设过的站走全局设置。')
            .width('100%')
            .fontSize(13)
            .fontColor(Theme.muted())
            .padding({ top: 12, bottom: 8 })
        }.width('100%')
        ListItem() {
          Text('已设置站点').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text()).padding({ top: 8, bottom: 4 })
        }.width('100%')
        ForEach(this.sites, (s: SiteSettings) => {
          ListItem() {
            Column({ space: 6 }) {
              Text(s.domain)
                .width('100%')
                .textAlign(TextAlign.Start)
                .fontSize(16)
                .fontColor(Theme.text())
              Text(this.describe(s))
                .width('100%')
                .textAlign(TextAlign.Start)
                .fontSize(12)
                .fontColor(Theme.muted())
                .wordBreak(WordBreak.BREAK_ALL)
              Row({ space: 12 }) {
                Button('编辑')
                  .layoutWeight(1)
                  .height(36)
                  .borderRadius(18)
                  .border({ width: 1, color: Theme.controlBorder() })
                  .padding({ left: 18, right: 18 })
                  .onClick(() => {
                    this.openEditDialog(s);
                  })
                  /* r819 内容区假挂载删，统一玻璃回落 */
                  .backgroundColor(Theme.glass())
                  .fontColor(Theme.text())
                   /* r859 去实时模糊，保留半透明玻璃色 */
                Button('删除')
                  .layoutWeight(1)
                  .height(36)
                  .borderRadius(18)
                  .padding({ left: 18, right: 18 })
                  .onClick(async () => {
                    await SiteSettingsStore.getInstance().remove(s.domain);
                    await this.reload();
                  })
                  .systemMaterial(Theme.material())
              }.width('100%').padding({ top: 4 })
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
            .padding(12)
            .backgroundColor(Theme.surface())
            .borderRadius(8)
          }.width('100%')
        })
      }
      .layoutWeight(1)
      .width('100%')
      .padding({ left: 16, right: 16, bottom: 16 })
      .clip(true)

      if (this.sites.length === 0) {
        Text('暂无站点单独设置。在浏览器里打开一个站，点“本站设置”添加。')
          .fontSize(14)
          .fontColor(Theme.muted())
          .padding(16)
      }
    }
    .padding({ bottom: 8 }) // r864 去底部灰色遮挡带
    .width('100%')
    .height('100%')
    .backgroundColor(Theme.background())
  }

  private describe(s: SiteSettings): string {
    const parts: string[] = [];
    parts.push(`广告拦截：${this.triText(s.adblock)}`);
    parts.push(`桌面模式：${this.triText(s.desktopMode)}`);
    parts.push(`JS：${this.triText(s.javascript)}`);
    if (s.userAgent.length > 0) {
      parts.push('自定义 UA');
    }
    if (s.blockWebsite === true) {
      parts.push('已屏蔽本站');
    }
    if (s.captureAudioVideo === false) {
      parts.push('本站不嗅探');
    }
    if (s.popupBlock === true) {
      parts.push('拦截弹窗');
    }
    return parts.join(' · ');
  }

  private triText(v: boolean | null): string {
    if (v === null) {
      return '跟随全局';
    }
    return v ? '开' : '关';
  }

  private static nextTri(v: boolean | null): boolean | null {
    if (v === null) {
      return true;
    }
    if (v === true) {
      return false;
    }
    return null;
  }
}

/**
 * 站点设置编辑弹窗（14 项三态 + 自定义 UA，对应原 1DM 的站点设置里
 * 可移植的部分）。编辑的是打开时传入值的独立副本，取消不回写。
 */
@CustomDialog
struct SiteSettingsEditDialog {
  controller?: CustomDialogController;
  domain: string = '';
  initialAdblock: boolean | null = null;
  initialDesktopMode: boolean | null = null;
  initialJavascript: boolean | null = null;
  initialPopupBlock: boolean | null = null;
  initialCaptureAudioVideo: boolean | null = null;
  initialBlockWebsite: boolean | null = null;
  initialForceZoom: boolean | null = null;
  initialForceTextSelection: boolean | null = null;
  initialForceContextMenu: boolean | null = null;
  initialSaveData: boolean | null = null;
  initialIgnoreSslErrors: boolean | null = null;
  initialDoNotTrack: boolean | null = null;
  initialRemoveIdentifyingHeaders: boolean | null = null;
  initialThirdPartyCookies: boolean | null = null;
  initialUserAgent: string = '';
  onSave: (settings: SiteSettings) => void = () => {};
  @State adblock: boolean | null = null;
  @State desktopMode: boolean | null = null;
  @State javascript: boolean | null = null;
  @State popupBlock: boolean | null = null;
  @State captureAudioVideo: boolean | null = null;
  @State blockWebsite: boolean | null = null;
  @State forceZoom: boolean | null = null;
  @State forceTextSelection: boolean | null = null;
  @State forceContextMenu: boolean | null = null;
  @State saveData: boolean | null = null;
  @State ignoreSslErrors: boolean | null = null;
  @State doNotTrack: boolean | null = null;
  @State removeIdentifyingHeaders: boolean | null = null;
  @State thirdPartyCookies: boolean | null = null;
  @State userAgent: string = '';

  aboutToAppear(): void {
    this.adblock = this.initialAdblock;
    this.desktopMode = this.initialDesktopMode;
    this.javascript = this.initialJavascript;
    this.popupBlock = this.initialPopupBlock;
    this.captureAudioVideo = this.initialCaptureAudioVideo;
    this.blockWebsite = this.initialBlockWebsite;
    this.forceZoom = this.initialForceZoom;
    this.forceTextSelection = this.initialForceTextSelection;
    this.forceContextMenu = this.initialForceContextMenu;
    this.saveData = this.initialSaveData;
    this.ignoreSslErrors = this.initialIgnoreSslErrors;
    this.doNotTrack = this.initialDoNotTrack;
    this.removeIdentifyingHeaders = this.initialRemoveIdentifyingHeaders;
    this.thirdPartyCookies = this.initialThirdPartyCookies;
    this.userAgent = this.initialUserAgent;
  }

  private nextTriState(v: boolean | null): boolean | null {
    if (v === null) {
      return true;
    }
    if (v === true) {
      return false;
    }
    return null;
  }

  private save(): void {
    const settings: SiteSettings = new SiteSettings(this.domain);
    settings.adblock = this.adblock;
    settings.desktopMode = this.desktopMode;
    settings.javascript = this.javascript;
    settings.popupBlock = this.popupBlock;
    settings.captureAudioVideo = this.captureAudioVideo;
    settings.blockWebsite = this.blockWebsite;
    settings.forceZoom = this.forceZoom;
    settings.forceTextSelection = this.forceTextSelection;
    settings.forceContextMenu = this.forceContextMenu;
    settings.saveData = this.saveData;
    settings.ignoreSslErrors = this.ignoreSslErrors;
    settings.doNotTrack = this.doNotTrack;
    settings.removeIdentifyingHeaders = this.removeIdentifyingHeaders;
    settings.thirdPartyCookies = this.thirdPartyCookies;
    settings.userAgent = this.userAgent.trim();
    this.onSave(settings);
    this.controller?.close();
  }

  build(): void {
    Column({ space: 12 }) {
      Text(this.domain)
        .width('100%').textAlign(TextAlign.Start)
        .fontSize(18)
        .fontWeight(FontWeight.Bold)
        .fontColor(Theme.text())
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      Text('开 / 关 / 跟随全局 三选一，用按钮切换')
        .width('100%')
        .fontSize(12)
        .fontColor(Theme.muted())
      Scroll() {
        Column({ space: 8 }) {
          Text('内容与拦截').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text()).width('100%').padding({ top: 12, bottom: 4 }) // r873
          Row({ space: 12 }) {
            Text('广告拦截').layoutWeight(1).fontSize(15).fontColor(Theme.text())
            Button(this.adblock === null ? '跟随全局' : (this.adblock ? '开' : '关'))
              .type(ButtonType.Capsule)
              .height(32)
              .padding({ left: 14, right: 14 })
              .borderRadius(16)
              .border({ width: 1, color: Theme.controlBorder() })
              .onClick(() => {
                this.adblock = this.nextTriState(this.adblock);
              })
              /* r819 内容区假挂载删，统一玻璃回落 */
              .backgroundColor(Theme.glass())
               /* r859 去实时模糊，保留半透明玻璃色 */
              .fontColor(Theme.text())
          }.width('100%').padding({ left: 12, right: 12, top: 6, bottom: 6 }).borderRadius(16).backgroundColor(Theme.rowBg())
          Row({ space: 12 }) {
            Text('桌面模式').layoutWeight(1).fontSize(15).fontColor(Theme.text())
            Button(this.desktopMode === null ? '跟随全局' : (this.desktopMode ? '开' : '关'))
              .type(ButtonType.Capsule)
              .height(32)
              .padding({ left: 14, right: 14 })
              .borderRadius(16)
              .border({ width: 1, color: Theme.controlBorder() })
              .onClick(() => {
                this.desktopMode = this.nextTriState(this.desktopMode);
              })
              /* r819 内容区假挂载删，统一玻璃回落 */
              .backgroundColor(Theme.glass())
               /* r859 去实时模糊，保留半透明玻璃色 */
              .fontColor(Theme.text())
          }.width('100%').padding({ left: 12, right: 12, top: 6, bottom: 6 }).borderRadius(16).backgroundColor(Theme.rowBg())
          Row({ space: 12 }) {
            Text('JavaScript').layoutWeight(1).fontSize(15).fontColor(Theme.text())
            Button(this.javascript === null ? '跟随全局' : (this.javascript ? '开' : '关'))
              .type(ButtonType.Capsule)
              .height(32)
              .padding({ left: 14, right: 14 })
              .borderRadius(16)
              .border({ width: 1, color: Theme.controlBorder() })
              .onClick(() => {
                this.javascript = this.nextTriState(this.javascript);
              })
              /* r819 内容区假挂载删，统一玻璃回落 */
              .backgroundColor(Theme.glass())
               /* r859 去实时模糊，保留半透明玻璃色 */
              .fontColor(Theme.text())
          }.width('100%').padding({ left: 12, right: 12, top: 6, bottom: 6 }).borderRadius(16).backgroundColor(Theme.rowBg())
          Row({ space: 12 }) {
            Text('弹窗拦截').layoutWeight(1).fontSize(15).fontColor(Theme.text())
            Button(this.popupBlock === null ? '跟随全局' : (this.popupBlock ? '开' : '关'))
              .type(ButtonType.Capsule)
              .height(32)
              .padding({ left: 14, right: 14 })
              .borderRadius(16)
              .border({ width: 1, color: Theme.controlBorder() })
              .onClick(() => {
                this.popupBlock = this.nextTriState(this.popupBlock);
              })
              /* r819 内容区假挂载删，统一玻璃回落 */
              .backgroundColor(Theme.glass())
               /* r859 去实时模糊，保留半透明玻璃色 */
              .fontColor(Theme.text())
          }.width('100%').padding({ left: 12, right: 12, top: 6, bottom: 6 }).borderRadius(16).backgroundColor(Theme.rowBg())
          Row({ space: 12 }) {
            Text('捕获音视频（嗅探）').layoutWeight(1).fontSize(15).fontColor(Theme.text())
            Button(this.captureAudioVideo === null ? '跟随全局' : (this.captureAudioVideo ? '开' : '关'))
              .type(ButtonType.Capsule)
              .height(32)
              .padding({ left: 14, right: 14 })
              .borderRadius(16)
              .border({ width: 1, color: Theme.controlBorder() })
              .onClick(() => {
                this.captureAudioVideo = this.nextTriState(this.captureAudioVideo);
              })
              /* r819 内容区假挂载删，统一玻璃回落 */
              .backgroundColor(Theme.glass())
               /* r859 去实时模糊，保留半透明玻璃色 */
              .fontColor(Theme.text())
          }.width('100%').padding({ left: 12, right: 12, top: 6, bottom: 6 }).borderRadius(16).backgroundColor(Theme.rowBg())
          Text('显示与操作').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text()).width('100%').padding({ top: 12, bottom: 4 }) // r873
          Row({ space: 12 }) {
            Text('强制允许缩放').layoutWeight(1).fontSize(15).fontColor(Theme.text())
            Button(this.forceZoom === null ? '跟随全局' : (this.forceZoom ? '开' : '关'))
              .type(ButtonType.Capsule)
              .height(32)
              .padding({ left: 14, right: 14 })
              .borderRadius(16)
              .border({ width: 1, color: Theme.controlBorder() })
              .onClick(() => {
                this.forceZoom = this.nextTriState(this.forceZoom);
              })
              /* r819 内容区假挂载删，统一玻璃回落 */
              .backgroundColor(Theme.glass())
               /* r859 去实时模糊，保留半透明玻璃色 */
              .fontColor(Theme.text())
          }.width('100%').padding({ left: 12, right: 12, top: 6, bottom: 6 }).borderRadius(16).backgroundColor(Theme.rowBg())
          Row({ space: 12 }) {
            Text('强制允许文本选择复制').layoutWeight(1).fontSize(15).fontColor(Theme.text())
            Button(this.forceTextSelection === null ? '跟随全局' : (this.forceTextSelection ? '开' : '关'))
              .type(ButtonType.Capsule)
              .height(32)
              .padding({ left: 14, right: 14 })
              .borderRadius(16)
              .border({ width: 1, color: Theme.controlBorder() })
              .onClick(() => {
                this.forceTextSelection = this.nextTriState(this.forceTextSelection);
              })
              /* r819 内容区假挂载删，统一玻璃回落 */
              .backgroundColor(Theme.glass())
               /* r859 去实时模糊，保留半透明玻璃色 */
              .fontColor(Theme.text())
          }.width('100%').padding({ left: 12, right: 12, top: 6, bottom: 6 }).borderRadius(16).backgroundColor(Theme.rowBg())
          Row({ space: 12 }) {
            Text('强制允许右键菜单').layoutWeight(1).fontSize(15).fontColor(Theme.text())
            Button(this.forceContextMenu === null ? '跟随全局' : (this.forceContextMenu ? '开' : '关'))
              .type(ButtonType.Capsule)
              .height(32)
              .padding({ left: 14, right: 14 })
              .borderRadius(16)
              .border({ width: 1, color: Theme.controlBorder() })
              .onClick(() => {
                this.forceContextMenu = this.nextTriState(this.forceContextMenu);
              })
              /* r819 内容区假挂载删，统一玻璃回落 */
              .backgroundColor(Theme.glass())
               /* r859 去实时模糊，保留半透明玻璃色 */
              .fontColor(Theme.text())
          }.width('100%').padding({ left: 12, right: 12, top: 6, bottom: 6 }).borderRadius(16).backgroundColor(Theme.rowBg())
          Row({ space: 12 }) {
            Text('省流量').layoutWeight(1).fontSize(15).fontColor(Theme.text())
            Button(this.saveData === null ? '跟随全局' : (this.saveData ? '开' : '关'))
              .type(ButtonType.Capsule)
              .height(32)
              .padding({ left: 14, right: 14 })
              .borderRadius(16)
              .border({ width: 1, color: Theme.controlBorder() })
              .onClick(() => {
                this.saveData = this.nextTriState(this.saveData);
              })
              /* r819 内容区假挂载删，统一玻璃回落 */
              .backgroundColor(Theme.glass())
               /* r859 去实时模糊，保留半透明玻璃色 */
              .fontColor(Theme.text())
          }.width('100%').padding({ left: 12, right: 12, top: 6, bottom: 6 }).borderRadius(16).backgroundColor(Theme.rowBg())
          Text('隐私与网络').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text()).width('100%').padding({ top: 12, bottom: 4 }) // r873
          Row({ space: 12 }) {
            Text('发送 Do Not Track').layoutWeight(1).fontSize(15).fontColor(Theme.text())
            Button(this.doNotTrack === null ? '跟随全局' : (this.doNotTrack ? '开' : '关'))
              .type(ButtonType.Capsule)
              .height(32)
              .padding({ left: 14, right: 14 })
              .borderRadius(16)
              .border({ width: 1, color: Theme.controlBorder() })
              .onClick(() => {
                this.doNotTrack = this.nextTriState(this.doNotTrack);
              })
              /* r819 内容区假挂载删，统一玻璃回落 */
              .backgroundColor(Theme.glass())
               /* r859 去实时模糊，保留半透明玻璃色 */
              .fontColor(Theme.text())
          }.width('100%').padding({ left: 12, right: 12, top: 6, bottom: 6 }).borderRadius(16).backgroundColor(Theme.rowBg())
          Row({ space: 12 }) {
            Text('移除识别头（Referer 等）').layoutWeight(1).fontSize(15).fontColor(Theme.text())
            Button(this.removeIdentifyingHeaders === null ? '跟随全局' : (this.removeIdentifyingHeaders ? '开' : '关'))
              .type(ButtonType.Capsule)
              .height(32)
              .padding({ left: 14, right: 14 })
              .borderRadius(16)
              .border({ width: 1, color: Theme.controlBorder() })
              .onClick(() => {
                this.removeIdentifyingHeaders = this.nextTriState(this.removeIdentifyingHeaders);
              })
              /* r819 内容区假挂载删，统一玻璃回落 */
              .backgroundColor(Theme.glass())
               /* r859 去实时模糊，保留半透明玻璃色 */
              .fontColor(Theme.text())
          }.width('100%').padding({ left: 12, right: 12, top: 6, bottom: 6 }).borderRadius(16).backgroundColor(Theme.rowBg())
          Row({ space: 12 }) {
            Text('第三方 Cookie').layoutWeight(1).fontSize(15).fontColor(Theme.text())
            Button(this.thirdPartyCookies === null ? '跟随全局' : (this.thirdPartyCookies ? '开' : '关'))
              .type(ButtonType.Capsule)
              .height(32)
              .padding({ left: 14, right: 14 })
              .borderRadius(16)
              .border({ width: 1, color: Theme.controlBorder() })
              .onClick(() => {
                this.thirdPartyCookies = this.nextTriState(this.thirdPartyCookies);
              })
              /* r819 内容区假挂载删，统一玻璃回落 */
              .backgroundColor(Theme.glass())
               /* r859 去实时模糊，保留半透明玻璃色 */
              .fontColor(Theme.text())
          }.width('100%').padding({ left: 12, right: 12, top: 6, bottom: 6 }).borderRadius(16).backgroundColor(Theme.rowBg())
          Text('危险').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text()).width('100%').padding({ top: 12, bottom: 4 })
          Row({ space: 12 }) {
            Text('屏蔽整个网站').layoutWeight(1).fontSize(15).fontColor(Theme.text())
            Button(this.blockWebsite === null ? '跟随全局' : (this.blockWebsite ? '开' : '关'))
              .type(ButtonType.Capsule)
              .height(32)
              .padding({ left: 14, right: 14 })
              .borderRadius(16)
              .border({ width: 1, color: Theme.controlBorder() })
              .onClick(() => {
                this.blockWebsite = this.nextTriState(this.blockWebsite);
              })
              /* r819 内容区假挂载删，统一玻璃回落 */
              .backgroundColor(Theme.glass())
               /* r859 去实时模糊，保留半透明玻璃色 */
              .fontColor(Theme.text())
          }.width('100%').padding({ left: 12, right: 12, top: 6, bottom: 6 }).borderRadius(16).backgroundColor(Theme.rowBg())
          Row({ space: 12 }) {
            Text('忽略 SSL 错误（鸿蒙不支持，仅记录）').layoutWeight(1).fontSize(15).fontColor(Theme.text())
            Button(this.ignoreSslErrors === null ? '跟随全局' : (this.ignoreSslErrors ? '开' : '关'))
              .type(ButtonType.Capsule)
              .height(32)
              .padding({ left: 14, right: 14 })
              .borderRadius(16)
              .border({ width: 1, color: Theme.controlBorder() })
              .onClick(() => {
                this.ignoreSslErrors = this.nextTriState(this.ignoreSslErrors);
              })
              /* r819 内容区假挂载删，统一玻璃回落 */
              .backgroundColor(Theme.glass())
               /* r859 去实时模糊，保留半透明玻璃色 */
              .fontColor(Theme.text())
          }.width('100%').padding({ left: 12, right: 12, top: 6, bottom: 6 }).borderRadius(16).backgroundColor(Theme.rowBg())
          Text('自定义 UA（空 = 跟随全局）')
            .width('100%')
            .fontSize(15)
            .fontColor(Theme.text())
            .margin({ top: 8 })
          TextInput({ text: this.userAgent, placeholder: '留空跟随全局' }).backgroundColor(Theme.inputBg())
            .width('100%')
            .height(40)
            .fontSize(14)
            .fontColor(Theme.text())
            .placeholderColor(Theme.muted())
            .borderRadius(20)
            .border({ width: 1, color: Theme.controlBorder() })
            .backgroundColor(Theme.glass())
             /* r859 去实时模糊，保留半透明玻璃色 */
            .onChange((v: string) => {
              this.userAgent = v;
            })
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        .padding({ right: 8, bottom: 8 })
      }
      .width('100%')
      .layoutWeight(1)
      .scrollBar(BarState.Off)
      .clip(true)
      Row({ space: 12 }) {
        Button('保存')
          .type(ButtonType.Capsule)
          .layoutWeight(1)
          .height(48)
          .borderRadius(20)
          .border({ width: 1, color: Theme.controlBorder() })
          /* r819 内容区假挂载删，统一玻璃回落 */
          .backgroundColor(Theme.dialogBtnBg()) /* r821 弹窗按钮白底 */
          .fontColor(Theme.text())
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .onClick(() => {
            this.save();
          })
      }.width('100%')
    }
    .width('100%')
    .height('85%')
    .padding(16)
    .alignItems(HorizontalAlign.Start)
  }
}
