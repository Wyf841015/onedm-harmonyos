/**
 * 脚本管理页（r632）：油猴脚本列表/启用禁用/删除，Greasy Fork 链接、粘贴源码、导入 .user.js，
 * 强力嗅探模式开关（主文档 CSP 剥离代发）。沉浸光感沿用 Theme.material/glass 口径。
 */
import promptAction from '@ohos.promptAction';
import common from '@ohos.app.ability.common';
import fs from '@ohos.file.fs';
import picker from '@ohos.file.picker';
import util from '@ohos.util';
import { UserscriptManager, UserscriptInfo } from '../services/UserscriptManager';
import { Theme } from '../services/Theme';
import { logWarn } from '../utils/Logger';

@Component
export struct Userscripts {
  @State scripts: UserscriptInfo[] = [];
  @State strongSniff: boolean = false;
  @State inputText: string = '';
  @State busy: boolean = false;

  aboutToAppear(): void {
    this.refresh();
  }

  private refresh(): void {
    const manager: UserscriptManager = UserscriptManager.getInstance();
    try {
      const context: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
      manager.init(context).then(() => {
        this.scripts = manager.getAll();
        this.strongSniff = manager.strongSniff;
      }).catch(() => {});
    } catch (e) {
      // 忽略
    }
    this.scripts = manager.getAll();
    this.strongSniff = manager.strongSniff;
  }

  private installFromInput(): void {
    const text: string = this.inputText.trim();
    if (text.length === 0 || this.busy) {
      return;
    }
    this.busy = true;
    const manager: UserscriptManager = UserscriptManager.getInstance();
    const isUrl: boolean = (text.startsWith('http://') || text.startsWith('https://')) &&
      text.indexOf('\n') < 0;
    const job: Promise<UserscriptInfo> = isUrl
      ? manager.installFromUrl(text)
      : manager.installFromCode(text);
    job.then((info: UserscriptInfo) => {
      this.busy = false;
      this.inputText = '';
      this.refresh();
      promptAction.showToast({ message: `脚本已安装：${info.name}` });
    }).catch((e: Error) => {
      this.busy = false;
      logWarn(`脚本安装失败: ${e.message}`);
      promptAction.showToast({ message: `安装失败：${e.message}` });
    });
  }

  private importFile(): void {
    if (this.busy) {
      return;
    }
    try {
      const context: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
      const documentPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker(context);
      const options: picker.DocumentSelectOptions = new picker.DocumentSelectOptions();
      options.maxSelectNumber = 1;
      options.fileSuffixFilters = ['.user.js', '.js'];
      documentPicker.select(options).then((uris: string[]) => {
        if (uris.length === 0) {
          return;
        }
        this.busy = true;
        try {
          const file: fs.File = fs.openSync(uris[0], fs.OpenMode.READ_ONLY);
          const stat: fs.Stat = fs.statSync(uris[0]);
          const buf: ArrayBuffer = new ArrayBuffer(stat.size);
          fs.readSync(file.fd, buf);
          fs.closeSync(file);
          const code: string = new util.TextDecoder().decodeToString(new Uint8Array(buf));
          UserscriptManager.getInstance().installFromCode(code, uris[0])
            .then((info: UserscriptInfo) => {
              this.busy = false;
              this.refresh();
              promptAction.showToast({ message: `脚本已导入：${info.name}` });
            })
            .catch((e: Error) => {
              this.busy = false;
              promptAction.showToast({ message: `导入失败：${e.message}` });
            });
        } catch (e) {
          this.busy = false;
          promptAction.showToast({ message: `读取文件失败：${(e as Error).message}` });
        }
      }).catch(() => {
        // 用户取消选择
      });
    } catch (e) {
      promptAction.showToast({ message: '打开文件选择器失败' });
    }
  }

  build() {
    Column() {
      Row({ space: 8 }) {
        Text('脚本管理').fontSize(20).fontWeight(FontWeight.Bold).fontColor(Theme.text())
        Blank()
        Button('导入文件').border({ width: 1, color: Theme.controlBorder() })
          .padding({ left: 18, right: 18 }).onClick(() => {
            this.importFile();
          }).systemMaterial(Theme.material()).backgroundColor(Theme.glass())
          .fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)
      }.padding({ left: 16, right: 16, top: 12, bottom: 12 })

      Column({ space: 8 }) {
        Row({ space: 8 }) {
          Column() {
            Text('强力嗅探模式').fontSize(15).fontColor(Theme.text())
            Text('主文档经代发剥离 CSP/X-Frame-Options，命中脚本的页面自动开启')
              .fontSize(12).fontColor(Theme.muted())
          }.alignItems(HorizontalAlign.Start).layoutWeight(1)
          Toggle({ type: ToggleType.Switch, isOn: this.strongSniff })
            .onChange((on: boolean) => {
              this.strongSniff = on;
              UserscriptManager.getInstance().setStrongSniff(on).catch(() => {});
              promptAction.showToast({ message: on ? '强力嗅探已开，刷新页面生效' : '强力嗅探已关' });
            })
        }.width('100%')
        TextArea({ text: this.inputText, placeholder: '粘贴 Greasy Fork 脚本页链接，或直接粘贴脚本源码' })
          .height(90).fontSize(13)
          .onChange((value: string) => {
            this.inputText = value;
          })
        Button(this.busy ? '处理中…' : '安装脚本')
          .width('100%')
          .border({ width: 1, color: Theme.controlBorder() })
          .onClick(() => {
            this.installFromInput();
          }).systemMaterial(Theme.material()).backgroundColor(Theme.glass())
          .fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)
      }.padding({ left: 16, right: 16, bottom: 12 })

      if (this.scripts.length === 0) {
        Text('还没有脚本。粘贴 Greasy Fork 链接/源码，或导入 .user.js 文件安装。')
          .padding(24).layoutWeight(1).textAlign(TextAlign.Center).fontColor(Theme.muted())
      } else {
        List({ space: 8 }) {
          ForEach(this.scripts, (s: UserscriptInfo) => {
            ListItem() {
              Column({ space: 4 }) {
                Row({ space: 8 }) {
                  Text(s.name).fontSize(15).fontWeight(FontWeight.Medium)
                    .fontColor(Theme.text()).layoutWeight(1)
                    .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                  Toggle({ type: ToggleType.Switch, isOn: s.enabled })
                    .onChange((on: boolean) => {
                      UserscriptManager.getInstance().setEnabled(s.id, on).then(() => {
                        this.refresh();
                      }).catch(() => {});
                    })
                }.width('100%')
                Text(`v${s.version.length > 0 ? s.version : '-'} · 匹配 ${s.matches.length + s.includes.length} 条规则`)
                  .fontSize(12).fontColor(Theme.muted())
                if (s.matches.length > 0) {
                  Text(s.matches.join('  ')).fontSize(11).fontColor(Theme.muted())
                    .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
                }
                Row({ space: 8 }) {
                  Blank()
                  Button('删除').border({ width: 1, color: Theme.controlBorder() })
                    .padding({ left: 18, right: 18 }).onClick(() => {
                      UserscriptManager.getInstance().remove(s.id).then(() => {
                        this.refresh();
                        promptAction.showToast({ message: '脚本已删除' });
                      }).catch(() => {});
                    }).systemMaterial(Theme.material()).backgroundColor(Theme.glass())
                    .fontColor('#E5484D').backgroundBlurStyle(BlurStyle.Thin)
                }.width('100%')
              }
              .padding(12)
              .backgroundColor(Theme.surface())
              .borderRadius(8)
              .alignItems(HorizontalAlign.Start)
            }
          }, (s: UserscriptInfo) => s.id + '_' + s.updatedAt + '_' + s.enabled)
        }.layoutWeight(1).padding({ left: 16, right: 16, bottom: 16 })
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(Theme.background())
  }
}
