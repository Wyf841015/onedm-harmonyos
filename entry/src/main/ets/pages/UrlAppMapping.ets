/**
 * 域名→App 映射管理页（原创实现）
 * 对应原 1DM 的 UrlToAppMappingActivity：增删改域名到 App 的映射
 * （内置默认首次使用时写入）。
 */
import promptAction from '@ohos.promptAction';
import { UrlAppMappingStore, UrlAppMapping } from '../services/UrlAppMappingStore';
import { Theme } from '../services/Theme';
import { Immersive } from '../services/Immersive';
import { PageScrollers } from '../services/PageScrollers';

@Component
export struct UrlAppMappingPage {
  @State mappings: UrlAppMapping[] = [];
  @State domainInput: string = '';
  @State mappingInput: string = '';
  @StorageProp('topInsetVp') topInsetVp: number = 48;

  async aboutToAppear(): Promise<void> {
    await this.reload();
  }

  private async reload(): Promise<void> {
    this.mappings = UrlAppMappingStore.getInstance().getAll();
  }




  /** r424：说明行本体（原 build 内联行抽出）。inList=true 作 List 首部
   * 条目时去掉自有横向 padding（List padding 承担），余逐项不变 */
  @Builder
  private urlMappingDescRow(inList: boolean) {
    Text('浏览器遇到匹配的域名时，提示用对应 App 打开。映射值是应用包名，可多个，用逗号分隔。')
      .width('100%').fontSize(13).fontColor(Theme.muted()).padding({ left: inList ? 0 : 16, right: inList ? 0 : 16, bottom: 8 })
  }

  /** r424：新增映射表单卡本体（原 build 内联卡抽出，代码逐项不变）；
   * 本页只作 List 首部条目用（列表恒在，无根列形态） */
  @Builder
  private urlMappingFormCard() {
    Column({ space: 12 }) {
      Text('新增映射').fontSize(15).fontColor(Theme.text())
      TextInput({ placeholder: '域名，如 *.youtube.com 或 example.com', text: this.domainInput })
        .width('100%')
        .onChange((v: string) => {
          this.domainInput = v;
        })
      TextInput({ placeholder: '应用包名，如 com.google.android.youtube', text: this.mappingInput })
        .width('100%')
        .onChange((v: string) => {
          this.mappingInput = v;
        })
      Button('添加 / 更新').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(async () => {
        const ok: boolean = await UrlAppMappingStore.getInstance().set(this.domainInput, this.mappingInput);
        if (ok) {
          this.domainInput = '';
          this.mappingInput = '';
          await this.reload();
          promptAction.showToast({ message: '已保存' });
        } else {
          promptAction.showToast({ message: '域名或包名不对（域名栏不能填 intent）' });
        }
      }).systemMaterial(Theme.material())
    }.width('100%').padding(12).backgroundColor(Theme.surface()).borderRadius(8)
  }

  build(): void {
    Column() {
      // 列表
      List({ space: 8, scroller: PageScrollers.urlAppMapping }) {
        // r424：栏高占位 + 说明行 + 新增表单卡作 List 首部条目
        // （HomeTab r422 同式）——滚动时头部随列表滑走、条目钻到宿主
        // 标题栏下成为渐变模糊的作用面（r423 根列形态实测无此效）
        ListItem() {
          Column().width('100%').height(this.topInsetVp + 56)
        }
        ListItem() {
          this.urlMappingDescRow(true)
        }
        ListItem() {
          this.urlMappingFormCard()
        }
        ForEach(this.mappings, (m: UrlAppMapping) => {
          ListItem() {
            // ListItem 子卡不给宽会按内容收缩：长包名卡满宽、短卡只占半屏（截图实证）
            // 域名左、编辑/删除右同行；不再显示包名行，长域名省略不挤按钮
            Row({ space: 8 }) {
              Text(m.domain).fontSize(15).fontColor(Theme.text())
                .layoutWeight(1)
                .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
              Button('编辑').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).flexShrink(0).onClick(() => {
                this.domainInput = m.domain;
                this.mappingInput = m.mapping;
              }).systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)
              Button('删除').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).flexShrink(0).onClick(async () => {
                await UrlAppMappingStore.getInstance().remove(m.domain);
                await this.reload();
              }).systemMaterial(Theme.material())
            }.width('100%').padding(12).backgroundColor(Theme.surface()).borderRadius(8)
          }
        })
      }.layoutWeight(1).width('100%').padding({ left: 16, right: 16, top: 8 })

    }.padding({ bottom: Immersive.navBarHeightVp + 24 }).width('100%').height('100%').backgroundColor(Theme.background())
  }
}
