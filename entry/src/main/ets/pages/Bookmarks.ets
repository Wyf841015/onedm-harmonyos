/**
 * 书签页（原创实现）
 * 对应原 1DM 的书签管理：打开、编辑、删除、书签小程序（点一下在浏览器当前页执行一段 JS）。
 * r308：按用户指令删光本页按钮——顶栏导出/导入、文件夹筛选 chips 行、底部新建文件夹
 * 输入+按钮行全删，列表恒显示全部书签（currentFolder 恒为 ''）；exportBookmarks /
 * importBookmarks 两个处理函数保留在代码里但已无入口不可达。
 * r309：按用户指令给收藏页补上历史页有的搜索框与「清空」按钮——标题行右上「清空」
 * （样式与历史页同款；行为=经 BookmarkStore.remove 逐条删光全部书签后 toast
 * 「书签已清空」，与历史页一样无空守卫），标题行下搜索框实时过滤（规则与
 * HistoryStore.search 一致：关键字去空白转小写，标题或地址包含即命中）。
 * r310：按用户指令删掉书签条目内的「打开/编辑/删除」按钮行，改与历史页一样左滑呼出
 * （HdsListItem + HdsSwipeActionOptions：蓝眼睛打开 / 绿铅笔编辑 / 红垃圾桶删除，
 * 回调与原按钮完全一致），点卡片=在浏览器打开。书签小程序行是另一套按钮
 * （在浏览器运行/删除），不在本次范围、未动。
 * r311：按用户要求左滑只留编辑（绿铅笔）与删除（红垃圾桶），去掉蓝眼睛「打开」；
 * 打开只走点卡片。
 */
import promptAction from '@ohos.promptAction';
import common from '@ohos.app.ability.common';
import { HdsListItem, HdsSwipeActionOptions, DeleteIconOptions } from '@kit.UIDesignKit';
import { SymbolGlyphModifier } from '@kit.ArkUI';
import { BookmarkStore, Bookmark, Bookmarklet } from '../services/BookmarkStore';
import { NavStore } from '../services/NavStore';
import { Theme } from '../services/Theme';
import { MediaHelper } from '../services/MediaHelper';
import { Immersive } from '../services/Immersive';

@Component
export struct Bookmarks {
  @State bookmarks: Bookmark[] = [];
  @State folders: string[] = [];
  @State currentFolder: string = '';
  @State bookmarklets: Bookmarklet[] = [];
  @State showEdit: boolean = false;
  @State editing: Bookmark | null = null;
  @State editTitle: string = '';
  @State editUrl: string = '';
  @State editFolder: string = '';
  @State newFolderName: string = '';
  @State keyword: string = '';
  @State searchToggleOn: boolean = false; // r825 Toggle 真材质宿主

  async aboutToAppear(): Promise<void> {
    await this.reload();
  }

  private async reload(): Promise<void> {
    const store: BookmarkStore = BookmarkStore.getInstance();
    this.bookmarks = store.getAll(this.currentFolder);
    this.folders = store.getFolders();
    this.bookmarklets = store.getBookmarklets();
  }

  /** r309：搜索过滤后的列表（规则与 HistoryStore.search 一致：关键字去空白转小写，
   * 标题或地址包含即命中；空关键字 = 全部）。列表项操作都按 b.id / b.url 定位，
   * 过滤后仍作用于真实书签。 */
  private visibleBookmarks(): Bookmark[] {
    const k: string = this.keyword.trim().toLowerCase();
    if (k.length === 0) {
      return this.bookmarks;
    }
    return this.bookmarks.filter((b: Bookmark) =>
      b.title.toLowerCase().includes(k) || b.url.toLowerCase().includes(k));
  }

  /** r310：在浏览器里打开这条书签（原行内「打开」按钮的逻辑） */
  private openBookmark(b: Bookmark): void {
    NavStore.push('BrowserLite', { url: b.url });
  }

  /** r310：编辑这条书签（原行内「编辑」按钮的逻辑：填好字段后打开编辑浮层） */
  private editBookmark(b: Bookmark): void {
    this.editing = b;
    this.editTitle = b.title;
    this.editUrl = b.url;
    this.editFolder = b.folder;
    this.showEdit = true;
  }

  /** r310：删除这条书签（原行内「删除」按钮的逻辑：立即删除，无确认无 toast） */
  private async deleteBookmark(b: Bookmark): Promise<void> {
    try {
      await BookmarkStore.getInstance().remove(b.id);
    } catch (e) {
      promptAction.showToast({ message: `删除书签失败: ${(e as Error).message || ''}` });
    }
    await this.reload();
  }

  /** r310：书签卡片内容（与历史页 entryCard 同构：标题行 + 地址行，喂给 HdsListItem 的 customItemBuilder） */
  @Builder
  private bookmarkCard(b: Bookmark) {
    Column() {
      Text(b.title).fontSize(15).fontColor(Theme.text()).maxLines(1)
      Text(b.url).fontSize(12).fontColor(Theme.muted()).maxLines(1)
    }.padding(12).width('100%')
    .backgroundColor(Theme.surface())
    .borderRadius(8)
    .margin({ bottom: 8 })
    // 点卡片在浏览器里打开（与历史页点卡行为一致）
    .onClick(() => {
      this.openBookmark(b);
    })
  }

  /**
   * r310：书签行左滑动作（与历史页 entrySwipeOptions 同构，HdsListItem 原生 swipeActionOptions）：
   * 绿铅笔（编辑）走 icons 数组，删除走 deleteIconOptions，回调与原行内按钮
   * 完全一致（编辑 editBookmark、删除 deleteBookmark 立即删除——书签删除
   * 本来就没有确认框）。符号 pencil 在 sysResource 里不存在，用 square_and_pencil。
   * 不启用 fullDeleteOptions：全滑是现状没有的新手势，且其 enableVibration 默认 true
   * 需要 VIBRATE 权限（本应用未声明）——保持只点红图标删除，与历史页一致。
   * r311：按用户要求去掉左滑里的「打开」（蓝眼睛）——打开改为点卡片（bookmarkCard 的
   * onClick 调 openBookmark，未动）。
   */
  private bookmarkSwipeOptions(b: Bookmark): HdsSwipeActionOptions {
    const pencil: SymbolGlyphModifier = new SymbolGlyphModifier($r('sys.symbol.square_and_pencil'));
    pencil.fontColor([Color.White]);
    pencil.fontSize(22);
    const del: DeleteIconOptions = {
      backgroundColor: '#FF0000',
      iconColor: Color.White,
      onAction: () => {
        this.deleteBookmark(b);
      }
    };
    const opts: HdsSwipeActionOptions = {
      icons: [{
        icon: pencil,
        backgroundColor: '#34C759',
        onAction: () => {
          this.editBookmark(b);
        }
      }],
      deleteIconOptions: del
    };
    return opts;
  }




  build(): void {
    Stack() {
      Column() {
      // 顶栏（r309：补「清空」，与历史页同款样式与行为——逐条 remove 清光全部书签）
      Row({ space: 8 }) {
        Text('书签').fontSize(20).fontWeight(FontWeight.Bold).fontColor(Theme.text()).layoutWeight(1)
        Button('清空').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40).borderRadius(20).onClick(async () => {
          const store: BookmarkStore = BookmarkStore.getInstance();
          const all: Bookmark[] = store.getAll('');
          // r751：逐条统计成败如实提示（原先任一条抛错整批中断且无提示）
          let done: number = 0;
          let failed: number = 0;
          for (const b of all) {
            try {
              await store.remove(b.id);
              done++;
            } catch (e) {
              failed++;
            }
          }
          await this.reload();
          promptAction.showToast({
            message: failed > 0 ? `书签删除成功 ${done} 条，失败 ${failed} 条` : '书签已清空'
          });
        })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundEffect(Theme.glassEffect())
      }.padding({ left: 16, right: 16, top: 56, bottom: 12 }).width('100%')

      // r309：搜索框（与历史页同款，输入即实时过滤）
      Toggle({ type: ToggleType.Button, isOn: $$this.searchToggleOn }) {
        TextInput({ placeholder: '搜索书签', text: this.keyword }).height(40).width('100%')
          .backgroundColor(Color.Transparent).border({ width: 0 })
          .fontColor(Theme.text()).placeholderColor(Theme.muted())
          .onChange((v: string) => {
            this.keyword = v;
          })
      }.height(40).borderRadius(20).margin({ left: 16, right: 16, bottom: 8 })
      .selectedColor(Color.Transparent).backgroundColor(Color.Transparent)
      .systemMaterial(Theme.barMaterial())
      .onChange(() => { this.searchToggleOn = false; })
      .priorityGesture(PanGesture({ fingers: 1, direction: PanDirection.Horizontal, distance: 12 }))

      // 书签列表（r310：HdsListItem，与历史页同构——卡片内容走 bookmarkCard，
      // 左滑走 bookmarkSwipeOptions，原行内打开/编辑/删除按钮行已删）
      List() {
        ForEach(this.visibleBookmarks(), (b: Bookmark) => {
          HdsListItem({
            customItemBuilder: () => {
              this.bookmarkCard(b);
            },
            swipeActionOptions: this.bookmarkSwipeOptions(b)
          })
        })
      }.layoutWeight(1).width('100%').padding({ left: 16, right: 16 })

      if (this.bookmarks.length === 0) {
        Text('暂无书签，在浏览器里打开网页后点“★ 收藏”添加').fontSize(14).fontColor(Theme.muted()).padding(16)
      } else if (this.visibleBookmarks().length === 0) {
        Text('无匹配书签').fontSize(14).fontColor(Theme.muted()).padding(16)
      }

      // 书签小程序
      if (this.bookmarklets.length > 0) {
        Text('书签小程序').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text()).padding({ left: 16, top: 16, bottom: 8 })
        ForEach(this.bookmarklets, (item: Bookmarklet) => {
          Row({ space: 8 }) {
            Text(item.name).fontSize(14).fontColor(Theme.text()).layoutWeight(1)
            Button('在浏览器运行').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(() => {
              NavStore.push('BrowserLite', { bookmarklet: item.script });
            })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundEffect(Theme.glassEffect())
        Button('删除').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(async () => {
              await BookmarkStore.getInstance().removeBookmarklet(item.name);
              await this.reload();
            })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundEffect(Theme.glassEffect())}.padding({ left: 16, right: 16, bottom: 8 })
        })
      }

    }.padding({ top: Immersive.statusBarHeightVp, bottom: Immersive.navBarHeightVp }).width('100%').height('100%').backgroundColor(Theme.background())

    // 编辑书签弹窗
    // r290：原「取消」按钮已删；本浮层不是 CustomDialog，改 Stack 底层点外侧取消
    //（回调与原按钮一致：showEdit = false，不保存），卡片是上层兄弟节点不误触
    if (this.showEdit && this.editing) {
      Stack() {
        Column().width('100%').height('100%').backgroundColor('rgba(0,0,0,0.22)')
          .onClick(() => {
            this.showEdit = false;
          })
        Column({ space: 12 }) {
          Text('编辑书签').fontSize(18).fontWeight(FontWeight.Bold).fontColor(Theme.text()).width('100%').textAlign(TextAlign.Start)
          TextInput({ placeholder: '标题', text: this.editTitle }).backgroundColor(Theme.inputBg())
            .onChange((v: string) => {
              this.editTitle = v;
            })
          TextInput({ placeholder: '地址', text: this.editUrl }).backgroundColor(Theme.inputBg())
            .onChange((v: string) => {
              this.editUrl = v;
            })
          TextInput({ placeholder: '文件夹（空 = 默认）', text: this.editFolder }).backgroundColor(Theme.inputBg())
            .onChange((v: string) => {
              this.editFolder = v;
            })
          Row({ space: 8 }) {
            Button('保存').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40).fontSize(15)
              .backgroundColor(Theme.glass()).fontColor($r('sys.color.font_primary')).borderRadius(20)
              .onClick(async () => {
              if (this.editing) {
                await BookmarkStore.getInstance().update(
                  this.editing.id, this.editTitle, this.editUrl, this.editFolder);
              }
              this.showEdit = false;
              await this.reload();
            })/* r819 内容区假挂载删，统一玻璃回落 */
          }
        }.padding(16).backgroundColor(Theme.glass())
      .border({ width: 0.8, color: Theme.glassBorder() })
      .shadow({ radius: 32, color: 'rgba(0, 0, 0, 0.22)', offsetY: 12 })
      .borderRadius(24).clip(true).width('92%')/* r819 内容区假挂载删，统一玻璃回落 */
      }.width('100%').height('100%')
    }
    }.width('100%').height('100%')
  }

  private async exportBookmarks(): Promise<void> {
    const html: string = BookmarkStore.getInstance().exportHtml();
    try {
      const context: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
      const path: string = MediaHelper.writeTextFile(context, 'bookmarks.html', html);
      promptAction.showToast({ message: `书签已导出到 ${path}` });
    } catch (e) {
      promptAction.showToast({ message: `导出失败: ${(e as Error).message}` });
    }
  }

  private async importBookmarks(): Promise<void> {
    try {
      const context: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
      const text: string = MediaHelper.readTextFile(context, 'bookmarks.html');
      if (text.length === 0) {
        promptAction.showToast({ message: '没找到 bookmarks.html，先把书签 HTML 文件放进下载目录' });
        return;
      }
      const count: number = await BookmarkStore.getInstance().importHtml(text);
      promptAction.showToast({ message: `导入了 ${count} 条书签` });
      await this.reload();
    } catch (e) {
      promptAction.showToast({ message: `导入失败: ${(e as Error).message}` });
    }
  }
}
