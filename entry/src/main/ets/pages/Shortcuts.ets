/**
 * 快捷方式管理页（原创实现）
 * 对应原 1DM 的 ShortcutMenuStripSettingsActivity：管理浏览器底部的快捷方式栏，
 * 新增（标题+链接+颜色）、删除、上下调序。栏本身显示在浏览器底部。
 */
import promptAction from '@ohos.promptAction';
import { HdsColorPicker } from '@kit.UIDesignKit';
import { ShortcutStore, ShortcutItem } from '../services/ShortcutStore';
import { Theme } from '../services/Theme';
import { Immersive } from '../services/Immersive';
import { PageScrollers } from '../services/PageScrollers';

const SHORTCUT_COLORS: string[] = ['#1A73E8', '#D93025', '#188038', '#E8710A', '#9334E6', '#00796B', '#5F6368'];

/** r288 A6：HdsNavigation 目标页（原生标题栏给标题，返回走导航栈），不再是 @Entry 路由页 */
@Component
export struct Shortcuts {
  @State items: ShortcutItem[] = [];
  @State titleInput: string = '';
  @State urlInput: string = '';
  @State colorInput: string = '#1A73E8';
  @StorageProp('topInsetVp') topInsetVp: number = 48;

  async aboutToAppear(): Promise<void> {
    await this.reload();
  }

  private async reload(): Promise<void> {
    this.items = ShortcutStore.getInstance().getAll();
  }

  build(): void {
    Column() {
      List({ scroller: PageScrollers.shortcuts }) {
        // r424：栏高占位 + 说明行 + 新增表单卡改作 List 首部条目
        // （HomeTab r422 同式）——滚动时头部随列表滑走、条目钻到宿主
        // 标题栏下成为渐变模糊的作用面（r423 根列形态实测无此效）。
        // 说明行的横向 16 改由 List padding 承担（去掉自有横向 padding）
        ListItem() {
          Column().width('100%').height(this.topInsetVp + 56)
        }
        ListItem() {
          Text('浏览器底部的快捷方式栏：点一下打开对应网页。')
            .fontSize(13).fontColor(Theme.muted()).padding({ bottom: 8 })
        }
        ListItem() {

      Column({ space: 12 }) {
        Text('新增快捷方式').fontSize(15).fontColor(Theme.text())
        TextInput({ placeholder: '标题，如 谷歌', text: this.titleInput }).backgroundColor(Theme.inputBg())
          .onChange((v: string) => {
            this.titleInput = v;
          })
        TextInput({ placeholder: '链接，如 https://www.google.com', text: this.urlInput }).backgroundColor(Theme.inputBg())
          .onChange((v: string) => {
            this.urlInput = v;
          })
        Text('颜色').fontSize(15).fontColor(Theme.text())
        // 当前选中的颜色预览（选色仍写入 colorInput，点“添加”时与原来一致地存进 ShortcutStore）
        Row({ space: 8 }) {
          Row().width(24).height(24).borderRadius(12).backgroundColor(this.colorInput)
            .border({ width: 1, color: Theme.controlBorder() })
          Text(this.colorInput).fontSize(13).fontColor(Theme.muted())
        }
        // r282：原生取色器（UIDesignKit 的 HdsColorPicker）替代固定 7 色点选；原 7 色改作取色器的收藏色
        HdsColorPicker({
          initialColor: '#1A73E8',
          initialFavoriteColors: SHORTCUT_COLORS,
          onColorSelected: (color: string) => {
            this.colorInput = color;
          }
        })
        Button('添加').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(async () => {
          const ok: boolean = await ShortcutStore.getInstance().add(this.titleInput, this.urlInput, this.colorInput);
          if (ok) {
            this.titleInput = '';
            this.urlInput = '';
            await this.reload();
          } else {
            promptAction.showToast({ message: '请填标题和链接' });
          }
        }).systemMaterial(Theme.material())
      }.padding(12).backgroundColor(Theme.surface()).borderRadius(8)
        }

        ForEach(this.items, (item: ShortcutItem) => {
          ListItem() {
            Row({ space: 8 }) {
              Text(item.title).fontSize(15).fontColor(Theme.text()).layoutWeight(1)
              Text(item.url).fontSize(12).fontColor(Theme.muted()).maxLines(1).layoutWeight(2)
              Button('↑').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(async () => {
                await ShortcutStore.getInstance().move(item.id, true);
                await this.reload();
              })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundEffect(Theme.glassEffect())
        Button('↓').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(async () => {
                await ShortcutStore.getInstance().move(item.id, false);
                await this.reload();
              })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundEffect(Theme.glassEffect())
        Button('删除').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(async () => {
                await ShortcutStore.getInstance().remove(item.id);
                await this.reload();
              })/* r819 内容区假挂载删，统一玻璃回落 */
            }.padding(12).backgroundColor(Theme.surface()).borderRadius(8)
          }
        })
      }.layoutWeight(1).width('100%').padding({ left: 16, right: 16, top: 8 })
    }.padding({ bottom: Immersive.navBarHeightVp }).width('100%').height('100%').backgroundColor(Theme.background())
  }
}
