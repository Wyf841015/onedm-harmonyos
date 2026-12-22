/**
 * 自定义主题预览/安装页（原创实现）
 * 对应原 1DM 的 CustomThemePreviewActivity：从 idmtheme 链接或粘贴的主题地址
 * 拉一个主题 JSON（标题、作者、描述、深色/浅色、强调色），预览后一键安装。
 * 注意：原版的在线主题商店是 1DM 自己的服务器（apps2sd.info），本移植不自带商店；
 * 这里支持任何公开的主题 JSON 地址（格式见下方注释），以及本地 theme.idmtheme 文件。
 *
 * 主题 JSON 格式：{"name":"…","author":"…","description":"…","dark":false,"accentColor":"#1A73E8"}
 */
import promptAction from '@ohos.promptAction';
import common from '@ohos.app.ability.common';
import { SettingsStore } from '../services/SettingsStore';
import { SettingsBackup } from '../services/SettingsBackup';
import { HttpClient } from '../utils/HttpClient';
import { Theme } from '../services/Theme';
import { logWarn } from '../utils/Logger';
import { Immersive } from '../services/Immersive';
import { NavStore } from '../services/NavStore';
import { PageScrollers } from '../services/PageScrollers';

interface ThemeInfo {
  name: string;
  author: string;
  description: string;
  dark: boolean;
  accentColor: string;
  url: string;
}

/** r288 A6：HdsNavigation 目标页（原生标题栏给标题，返回走导航栈），不再是 @Entry 路由页；
 * 主题链接参数由宿主的 destinationBuilder 通过 navThemeUrl 传入（原 router.getParams） */
@Component
export struct ThemePreview {
  /** 宿主传入的主题链接（深链进来时有值；页面里手动粘贴地址走 themeUrl 状态，不经这里） */
  @Prop navThemeUrl: string = '';
  @State themeUrl: string = '';
  @State theme: ThemeInfo | null = null;
  @State loading: boolean = false;
  @State errorMsg: string = '';
  @StorageProp('topInsetVp') topInsetVp: number = 48;

  aboutToAppear(): void {
    const url: string = this.navThemeUrl;
    if (url.length > 0) {
      this.themeUrl = url;
      this.fetchTheme(url);
    }
  }

  private async fetchTheme(url: string): Promise<void> {
    this.loading = true;
    this.errorMsg = '';
    this.theme = null;
    try {
      const text: string = await HttpClient.fetchText(url);
      const obj = JSON.parse(text) as Record<string, string | boolean>;
      const info: ThemeInfo = {
        name: (obj.name ?? '未命名主题') as string,
        author: (obj.author ?? '') as string,
        description: (obj.description ?? '') as string,
        dark: (obj.dark ?? false) as boolean,
        // r751：强调色格式校验，非法值回退默认蓝（防脏主题把材质色带坏）
        accentColor: ThemePreview.validAccentColor((obj.accentColor ?? '') as string),
        url: url
      };
      this.theme = info;
    } catch (e) {
      this.errorMsg = `拉取主题失败: ${(e as Error).message}`;
      logWarn(this.errorMsg);
    }
    this.loading = false;
  }

  /** r751：强调色须为 #RRGGBB / #AARRGGBB，否则回退默认 */
  private static validAccentColor(color: string): string {
    return /^#([0-9a-fA-F]{6}|[0-9a-fA-F]{8})$/.test(color) ? color : '#1A73E8';
  }

  private async installTheme(): Promise<void> {
    if (!this.theme) {
      return;
    }
    const s: SettingsStore = SettingsStore.getInstance();
    s.themeMode = this.theme.dark ? 'dark' : 'light';
    s.accentColor = this.theme.accentColor;
    await s.save();
    promptAction.showToast({ message: `已安装主题「${this.theme.name}」，重启应用后生效` });
    NavStore.pop();
  }


  build(): void {
    Column() {
      Text('从主题链接拉取主题预览并安装。主题 JSON 格式：{"name","author","description","dark","accentColor"}。')
        .fontSize(13).fontColor(Theme.muted()).padding({ left: 16, right: 16, top: 12, bottom: 8 })

      Row({ space: 8 }) {
        TextInput({ placeholder: '主题 JSON 地址，如 https://…/theme.json', text: this.themeUrl }).backgroundColor(Theme.inputBg())
          .layoutWeight(1)
          .onChange((v: string) => {
            this.themeUrl = v;
          })
        Button('预览').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(() => {
          if (this.themeUrl.trim().length > 0) {
            this.fetchTheme(this.themeUrl.trim());
          }
        })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundEffect(Theme.glassEffect())}.padding({ left: 16, right: 16, bottom: 8 })

      Button('从本地 theme.idmtheme 导入').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(async () => {
        try {
          const ctx = getContext(this) as common.UIAbilityContext;
          const ok: boolean = await SettingsBackup.importTheme(ctx);
          promptAction.showToast({ message: ok ? '主题已导入' : '没找到 theme.idmtheme' });
          if (ok) {
            NavStore.pop();
          }
        } catch (e) {
          promptAction.showToast({ message: `导入失败: ${(e as Error).message}` });
        }
      }).margin({ left: 16, bottom: 8 })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundEffect(Theme.glassEffect())
        if (this.loading) {
        Text('拉取中…').fontSize(14).fontColor(Theme.muted()).padding(16)
      } else if (this.errorMsg.length > 0) {
        Text(this.errorMsg).fontSize(14).fontColor(Color.Red).padding(16)
      } else if (this.theme) {
        Column() {
          Text(this.theme.name).fontSize(18).fontWeight(FontWeight.Bold).fontColor(Theme.text())
          Text(this.theme.author.length > 0 ? `作者：${this.theme.author}` : '作者未知')
            .fontSize(14).fontColor(Theme.muted())
          Text(this.theme.dark ? '深色主题' : '浅色主题').fontSize(14).fontColor(Theme.text())
          Text(this.theme.description).fontSize(14).fontColor(Theme.text())
          Row() {
            Text('强调色：').fontSize(14).fontColor(Theme.text())
            Button('').width(36).height(36).backgroundColor(Theme.withAlpha(this.theme.accentColor, 'B3')).borderRadius(18).systemMaterial(Theme.material(this.theme.accentColor)) // r820 真材质不叠自绘
            Text(this.theme.accentColor).fontSize(14).fontColor(Theme.muted())
          }.padding({ top: 8 })
          Text(this.theme.url).fontSize(12).fontColor(Theme.muted()).maxLines(1)
          Button('安装这个主题').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(() => {
            this.installTheme();
          }).margin({ top: 16 }).systemMaterial(Theme.material())
        }.padding(16).backgroundColor(Theme.surface()).borderRadius(8).alignItems(HorizontalAlign.Start)
      } else {
        Text('粘贴一个主题 JSON 地址，点“预览”查看。原版的在线主题商店是 1DM 自己的服务器，本移植不自带商店。')
          .fontSize(14).fontColor(Theme.muted()).padding(16)
      }
    }.padding({ top: this.topInsetVp + 56, bottom: Immersive.navBarHeightVp }).width('100%').height('100%').backgroundColor(Theme.background())
  }
}
