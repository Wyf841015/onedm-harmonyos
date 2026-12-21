/**
 * 通用沉浸光感弹窗外壳。
 *
 * 为什么要有它：官方 FAQ 写明「沉浸光感只在 Navigation/NavDestination 标题栏、或 barPosition=End 的底部
 * TabBar 里渲染」，普通内容区里给 Column 设 systemMaterial 是不出效果的；
 * 但**弹窗类组件**（CustomDialog 等）从 API 26 起在选项里支持 systemMaterial——
 * 所以内容区要做玻璃效果，正确路径是把浮层做成 CustomDialog，把材质配在 Controller 上。
 *
 * 用法：controller 里 `builder: GlassDialog({ contentBuilder: this.xxxContent, onDismiss: ... })`，
 * 并在 options 里给 `systemMaterial: Theme.materialOrFallback()`。
 * 内容根保持透明，不要自己再铺 background/backgroundBlurStyle（会盖住材质）。
 */
import { Theme } from '../services/Theme';

@CustomDialog
export struct GlassDialog {
  controller?: CustomDialogController;
  @BuilderParam contentBuilder: () => void;
  onDismiss: () => void = () => {};
  /** r275：true 时内容在根 Column 里左对齐（默认 false = 居中，与旧行为一致）。
   * 定位菜单（TopStart+offset）需要内容紧贴弹窗左上角，居中会把卡片再往右推
   * (弹窗宽-卡片宽)/2。r277 注：Controller 的 customStyle 必须保持 false（背板
   * 材质只在 false 时渲染），位置由 alignStart + 调用方 dy 减 topInsetVp 补偿。 */
  alignStart: boolean = false;
  /** r778：纯菜单/单选/信息窗传 false 无取消钮（autoCancel=true 点空白/返回/侧滑关）；
   * 输入/主操作窗保留取消钮（autoCancel=false 点空白不关，侧滑/返回经 onWillDismiss
   * PRESS_BACK 关闭）；内容自带取消钮时传 false 防重复 */
  showCancel: boolean = true;

  aboutToDisappear(): void {
    this.onDismiss();
  }

  build() {
    Column() {
      this.contentBuilder()
      if (this.showCancel) {
        Row() {
          Button('取消').border({ width: 1, color: Theme.controlBorder() })
            .systemMaterial(Theme.material()).layoutWeight(1).height(48).borderRadius(24).fontSize(15)
            .backgroundColor(Theme.glass()).backgroundBlurStyle(BlurStyle.Thin)
            .fontColor(Theme.text()).focusable(false)
            .onClick(() => {
              this.controller?.close();
            })
        }.width('100%').padding({ left: 16, right: 16, bottom: 16 })
      }
    }
    .width('100%')
    .alignItems(this.alignStart ? HorizontalAlign.Start : HorizontalAlign.Center)
    .backgroundColor(Color.Transparent)
  }
}
