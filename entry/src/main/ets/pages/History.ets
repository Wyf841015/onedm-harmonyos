/**
 * 浏览器历史页（原创实现）
 * 对应原 1DM 的 BrowserHistoryActivity：历史列表、搜索、清空、单条打开/删除。
 * 点一条历史在浏览器里打开。
 * r308：按用户指令删光本页按钮只留「清空」——多选入口、排序/数量 chips 行、
 * 按天数清除行、已选删除行全删；多选/排序/限量逻辑保留在代码里但无入口不可达，
 * 列表按默认状态（日期倒序、上限 100）显示。
 */
import promptAction from '@ohos.promptAction';
import { HdsListItem, HdsSwipeActionOptions, DeleteIconOptions } from '@kit.UIDesignKit';
import { SymbolGlyphModifier } from '@kit.ArkUI';
import { HistoryStore, HistoryEntry } from '../services/HistoryStore';
import { Theme } from '../services/Theme';
import { Immersive } from '../services/Immersive';
import { NavStore } from '../services/NavStore';

/** 排序方式 */
type HistorySort = 'date_desc' | 'date_asc' | 'title_desc' | 'title_asc';

/** r288 A6：HdsNavigation 目标页（页眉带清空按钮——r308 起只剩它，是复合形态，宿主隐藏原生
 * 标题栏、页眉保持原样；返回走导航栈），不再是 @Entry 路由页 */
@Component
export struct History {
  @State entries: HistoryEntry[] = [];
  @State keyword: string = '';
  @State searchToggleOn: boolean = false; // r825 Toggle 真材质宿主
  @State sortMode: HistorySort = 'date_desc';
  /** 显示上限：100/500/1000/0=全部 */
  @State limit: number = 100;
  @State selecting: boolean = false;
  @State selected: Set<string> = new Set<string>();
  @State clearDaysText: string = '30';

  async aboutToAppear(): Promise<void> {
    await this.reload();
  }

  private async reload(): Promise<void> {
    this.entries = HistoryStore.getInstance().search(this.keyword);
  }

  /** r269：在浏览器里打开这条历史（复用原来行内“打开”按钮的逻辑） */
  private openEntry(e: HistoryEntry): void {
    NavStore.push('BrowserLite', { url: e.url });
  }

  /** r269：删除这条历史（复用原来行内“删除”按钮的逻辑） */
  private async deleteEntry(e: HistoryEntry): Promise<void> {
    await HistoryStore.getInstance().remove(e.url);
    await this.reload();
  }

  /** r284：历史卡片内容（原 ListItem 内的 Column 原样抽出，喂给 HdsListItem 的 customItemBuilder） */
  @Builder
  private entryCard(e: HistoryEntry) {
    Column() {
      Row() {
        if (this.selecting) {
          Checkbox({ name: e.url, group: 'history_sel' })
            .select(this.selected.has(e.url))
            .onChange((v: boolean) => {
              if (v) {
                this.selected.add(e.url);
              } else {
                this.selected.delete(e.url);
              }
            })
        }
        Text(e.title).fontSize(15).fontColor(Theme.text()).maxLines(1).layoutWeight(1)
      }
      Text(e.url).fontSize(12).fontColor(Theme.muted()).maxLines(1)
      Text(new Date(e.visitedAt).toLocaleString()).fontSize(12).fontColor(Theme.muted())
    }.padding(12).width('100%')
    .backgroundColor(Theme.surface())
    .borderRadius(8)
    .margin({ bottom: 8 })
    // r269：点卡片在浏览器里打开；多选模式下不打开（只由 Checkbox 勾选）
    .onClick(() => {
      if (!this.selecting) {
        this.openEntry(e);
      }
    })
  }

  /**
   * r284：历史行左滑动作（HdsListItem 原生 swipeActionOptions，替代 r269 手拼 .swipeAction）：
   * 蓝眼睛（打开）走 icons 数组，删除走 deleteIconOptions，回调与 r269 完全一致
   * （打开 openEntry、删除 deleteEntry 立即删除——历史删除本来就没有确认框）。
   * 不启用 fullDeleteOptions：全滑是现状没有的新手势，且其 enableVibration 默认 true
   * 需要 VIBRATE 权限（本应用未声明）——保持只点红图标删除，与现状一致。
   * 多选模式返回 undefined（不启用左滑，与 r269 的空对象同义）。
   */
  private entrySwipeOptions(e: HistoryEntry): HdsSwipeActionOptions | undefined {
    if (this.selecting) {
      return undefined;
    }
    const eye: SymbolGlyphModifier = new SymbolGlyphModifier($r('sys.symbol.eye'));
    eye.fontColor([Color.White]);
    eye.fontSize(22);
    const del: DeleteIconOptions = {
      backgroundColor: '#FF0000',
      iconColor: Color.White,
      onAction: () => {
        this.deleteEntry(e);
      }
    };
    const opts: HdsSwipeActionOptions = {
      icons: [{
        icon: eye,
        backgroundColor: '#007AFF',
        onAction: () => {
          this.openEntry(e);
        }
      }],
      deleteIconOptions: del
    };
    return opts;
  }

  /** 排序 + 限量后的列表 */
  private visibleEntries(): HistoryEntry[] {
    let list: HistoryEntry[] = this.entries.slice();
    if (this.sortMode === 'date_asc') {
      list.sort((a: HistoryEntry, b: HistoryEntry) => a.visitedAt - b.visitedAt);
    } else if (this.sortMode === 'title_desc') {
      list.sort((a: HistoryEntry, b: HistoryEntry) => b.title.localeCompare(a.title));
    } else if (this.sortMode === 'title_asc') {
      list.sort((a: HistoryEntry, b: HistoryEntry) => a.title.localeCompare(b.title));
    } else {
      list.sort((a: HistoryEntry, b: HistoryEntry) => b.visitedAt - a.visitedAt);
    }
    if (this.limit > 0) {
      list = list.slice(0, this.limit);
    }
    return list;
  }

  /** r288 A6：返回改走导航栈的原生返回（标题栏隐藏时同样有效），
   * 原自研边缘右滑返回已删——它和导航的原生侧滑返回会同一次手势触发两次 pop */


  build(): void {
    Column() {
      Row({ space: 8 }) {
        Text('历史').fontSize(20).fontWeight(FontWeight.Bold).fontColor(Theme.text()).layoutWeight(1)
        Button('清空').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40).borderRadius(20).onClick(async () => {
          await HistoryStore.getInstance().clear();
          await this.reload();
          promptAction.showToast({ message: '历史已清空' });
        })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundEffect(Theme.glassEffect())}.padding({ left: 16, right: 16, top: 56, bottom: 12 }).width('100%')

      Toggle({ type: ToggleType.Button, isOn: $$this.searchToggleOn }) {
        TextInput({ placeholder: '搜索历史', text: this.keyword }).height(40).width('100%')
          .backgroundColor(Color.Transparent).border({ width: 0 })
          .fontColor(Theme.text()).placeholderColor(Theme.muted())
          .onChange((v: string) => {
            this.keyword = v;
            this.reload();
          })
      }.height(40).borderRadius(20).margin({ left: 16, right: 16, bottom: 8 })
      .selectedColor(Color.Transparent).backgroundColor(Color.Transparent)
      .systemMaterial(Theme.barMaterial())
      .onChange(() => { this.searchToggleOn = false; })
      .priorityGesture(PanGesture({ fingers: 1, direction: PanDirection.Horizontal, distance: 12 }))

      this.buildHistoryContent(this.visibleEntries())
    }.padding({ top: Immersive.statusBarHeightVp, bottom: Immersive.navBarHeightVp }).width('100%').height('100%').backgroundColor(Theme.background())
  }

  /** r751（审查表 History:170 ✅）：列表+空状态抽成 builder，visibleEntries
   * 只算一次（旧写法 ForEach 与空状态判断各算一遍，重复复制排序截取） */
  @Builder
  private buildHistoryContent(visible: HistoryEntry[]) {
      List() {
        ForEach(visible, (e: HistoryEntry) => {
          // r284：HdsListItem 原生列表行（卡片内容走 entryCard，左滑走 entrySwipeOptions）；多选模式下不启用左滑
          HdsListItem({
            customItemBuilder: () => {
              this.entryCard(e);
            },
            swipeActionOptions: this.entrySwipeOptions(e)
          })
        })
      }.layoutWeight(1).width('100%').padding({ left: 16, right: 16 })

      if (visible.length === 0) {
        Text('暂无历史记录').fontSize(14).fontColor(Theme.muted()).padding(16)
      }
  }
}
