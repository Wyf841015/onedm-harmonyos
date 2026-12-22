/**
 * 密码管理页（原创实现）
 * 对应原 1DM 的密码管理器：列出浏览器保存过的网站密码（只显示站点和账号，不显示密码原文），
 * 可删除某条。密码本身 AES 加密存着，删了就找不回来。
 */
import promptAction from '@ohos.promptAction';
import { PasswordStore, SavedPassword } from '../services/PasswordStore';
import { Theme } from '../services/Theme';
import { Immersive } from '../services/Immersive';
import { PageScrollers } from '../services/PageScrollers';

@Component
export struct Passwords {
  @State entries: SavedPassword[] = [];
  @StorageProp('topInsetVp') topInsetVp: number = 48;

  aboutToAppear(): void {
    this.reload();
  }

  private reload(): void {
    this.entries = PasswordStore.getInstance().getAllEntries();
  }




  /** r424：说明行本体（原 build 内联行抽出）。inList=true 作 List 首部
   * 条目时去掉自有横向 padding（List padding 承担），余逐项不变 */
  @Builder
  private passwordsDescRow(inList: boolean) {
    Column() {
      Text('已保存密码').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text()).padding({ left: inList ? 0 : 16, right: inList ? 0 : 16, bottom: 4 })
      Text('浏览器保存的网站账号。密码 AES 加密存储，这里不显示原文；打开对应网站时自动填。')
      .fontSize(13).fontColor(Theme.muted()).padding({ left: inList ? 0 : 16, right: inList ? 0 : 16, bottom: 8 })
    }.alignItems(HorizontalAlign.Start)
  }

  build(): void {
    Column() {
      // r424：占位与说明行改住进 List 首部（见 List 内注）；空态没有
      // List，两者仍在根列原样渲染（不滚动、无穿栏需求）
      if (this.entries.length === 0) {
        Column().width('100%').height(this.topInsetVp + 56)
        this.passwordsDescRow(false)
      }

      if (this.entries.length === 0) {
        Text('还没有保存的密码。在浏览器里登录网站时，点“保存密码”就会出现在这里。')
          .fontSize(14).fontColor(Theme.muted()).padding(16)
      } else {
        List({ scroller: PageScrollers.passwords }) {
          // r424：栏高占位 + 说明行作 List 首部条目（HomeTab r422
          // 同式）——滚动时说明行随列表滑走、条目钻到宿主标题栏下成为
          // 渐变模糊的作用面（r423 根列形态实测无此效）
          ListItem() {
            Column().width('100%').height(this.topInsetVp + 56)
          }
          ListItem() {
            this.passwordsDescRow(true)
          }
          ForEach(this.entries, (e: SavedPassword) => {
            ListItem() {
              Row() {
                Column() {
                  Text(e.host).fontSize(15).fontColor(Theme.text())
                  Text(e.username.length > 0 ? e.username : '（无账号名）').fontSize(13).fontColor(Theme.muted())
                }.layoutWeight(1).alignItems(HorizontalAlign.Start)
                Button('删除').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(async () => {
                  await PasswordStore.getInstance().deletePassword(e.host, e.username);
                  this.reload();
                  promptAction.showToast({ message: '已删除' });
                }).systemMaterial(Theme.material())
              }.padding(12).backgroundColor(Theme.surface()).borderRadius(8)
            }
          })
        }.layoutWeight(1).width('100%').padding({ left: 16, right: 16 })
      }
    }.padding({ bottom: 8 }) // r864 去底部灰色遮挡带.width('100%').height('100%').backgroundColor(Theme.background())
  }
}
