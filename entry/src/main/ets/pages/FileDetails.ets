/**
 * 文件“详细信息”视图（r254 布局改版新增）。
 * 从文件页点文件卡片或长按菜单“详细信息”进来：顶部垃圾桶（删除选中，
 * 无选中时置灰不可点）+ 多选；下方是共用的文件列表（搜索框、筛选芯片、文件卡片、
 * 多选模式、底部悬浮操作条），列表内点卡片弹文件详情弹窗。
 * 初始筛选沿用文件页当时的筛选（router 参数 filter）。
 * r290：顶部 ✕（返回）已按用户要求删除，返回走导航侧滑。
 */
import { Theme } from '../services/Theme';
import { FileListView } from '../components/FileListView';

/** r288 A6：HdsNavigation 目标页（页眉带删除/多选按钮，是复合形态，宿主隐藏原生
 * 标题栏、页眉保持原样；返回走导航栈），不再是 @Entry 路由页；初始筛选由宿主经
 * filterParam 传入（原 router 参数 filter） */
@Component
export struct FileDetails {
  /** 宿主传入的初始筛选（原 router 参数 filter） */
  @Prop filterParam: string = '';
  /** r291：变化时同步 AppStorage 'fileDetailsMultiSelect'，供宿主目标页 onBackPressed 判断返回手势是否先退出多选 */
  @Watch('onMultiSelectChanged') @State multiSelect: boolean = false;
  @State selectedPaths: string[] = [];
  /** r291：退出多选信号（宿主 onBackPressed 在多选时自增 'fileDetailsMultiExit' 并消费返回手势，本页收到后退出多选） */
  @StorageProp('fileDetailsMultiExit') @Watch('onFileDetailsMultiExitSignal') fileDetailsMultiExit: number = 0;
  @State allSelected: boolean = false;
  @State selectAllSignal: number = 0;
  /** 发给 FileListView 的删除信号：自增触发删除确认弹窗 */
  @State deleteSignal: number = 0;
  @State initialFilter: string = 'all';
  /** 状态栏高度（r255 同款：顶栏 top 留出状态栏，防与状态栏重叠） */
  @StorageProp('topInsetVp') topInsetVp: number = 48;

  aboutToAppear(): void {
    AppStorage.setOrCreate<boolean>('fileDetailsMultiSelect', this.multiSelect);
    if (this.filterParam.length > 0) {
      this.initialFilter = this.filterParam;
    }
  }

  aboutToDisappear(): void {
    // 页面销毁后清掉标志，避免残留 true 让下一次打开时宿主白消费一次返回手势
    AppStorage.setOrCreate<boolean>('fileDetailsMultiSelect', false);
  }

  /** r291：多选状态变化时发布到 AppStorage（宿主 onBackPressed 据此决定返回手势先退出多选） */
  private onMultiSelectChanged(): void {
    AppStorage.setOrCreate<boolean>('fileDetailsMultiSelect', this.multiSelect);
  }

  /** r291：收到宿主转来的退出信号且正在多选时退出（逻辑与原顶栏「取消」onClick 一致） */
  private onFileDetailsMultiExitSignal(): void {
    if (this.multiSelect) {
      this.multiSelect = false;
      this.selectedPaths = [];
      this.allSelected = false;
    }
  }

  build() {
    Column() {
      // 顶部栏：标题 | 垃圾桶（删选中）| 多选（r290：✕ 返回钮已删，侧滑返回）
      Row({ space: 8 }) {
        Text('详细信息').fontSize(20).fontWeight(FontWeight.Bold).fontColor(Theme.text()).layoutWeight(1)
        // 垃圾桶：删除选中文件；无选中时置灰不可点（不是假按钮：无选中时本来就无事可删）
        Button() {
          SymbolGlyph($r('sys.symbol.trash')).fontSize(18)
            .fontColor([this.selectedPaths.length > 0 ? Color.Red : Theme.muted()])
        }.border({ width: 1, color: Theme.controlBorder() }).width(40).height(40).borderRadius(20)
        /* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).backgroundEffect(Theme.glassEffect())
        .enabled(this.selectedPaths.length > 0)
        .opacity(this.selectedPaths.length > 0 ? 1 : 0.5)
        .onClick(() => {
          this.deleteSignal++;
        })
        if (this.multiSelect) {
          Button(this.allSelected ? '取消全选' : '全选').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40)
            .borderRadius(20).fontSize(13)
            /* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundEffect(Theme.glassEffect())
            .onClick(() => {
              this.selectAllSignal++;
            })
          // r290：顶栏「取消」已按用户要求删除；
          // r291：退出多选走返回手势（宿主 onBackPressed 经 AppStorage
          // 'fileDetailsMultiExit' 信号通知本页，见 onFileDetailsMultiExitSignal）
        } else {
          Button('多选').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40)
            .borderRadius(20).fontSize(13)
            /* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundEffect(Theme.glassEffect())
            .onClick(() => {
              this.multiSelect = true;
              this.allSelected = false;
            })
        }
      }.padding({ left: 16, right: 16, top: Math.max(this.topInsetVp, 36) + 56, bottom: 4 }).width('100%')

      FileListView({
        multiSelect: $multiSelect,
        selectedPaths: $selectedPaths,
        allSelected: $allSelected,
        selectAllSignal: this.selectAllSignal,
        deleteSignal: this.deleteSignal,
        initialFilter: this.initialFilter,
        bottomOffset: 24,
        tapMode: 'dialog'
      })
    }.width('100%').height('100%').backgroundColor(Theme.background())
  }
}
