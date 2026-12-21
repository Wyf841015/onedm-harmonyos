/**
 * Google Drive 浏览器（原创实现）
 * 对应原 1DM 的 Google Drive 文件夹下载：OAuth 授权后浏览 Drive 文件夹并下载文件。
 * 授权流程：填 Google Cloud Console 建的“桌面应用”OAuth Client ID → 生成授权链接 →
 * 在浏览器里登录 Google → 谷歌跳到 http://127.0.0.1:8080/?code=xxx（页面会报错，但 code 在地址栏里）→
 * 把 code 复制回来粘贴 → 换 access_token → 浏览文件夹、下载文件（带 Authorization 头）。
 */
import promptAction from '@ohos.promptAction';
import { DriveClient, DriveFile } from '../services/DriveClient';
import { DownloadEngine } from '../services/DownloadEngine';
import { SettingsStore } from '../services/SettingsStore';
import { Theme } from '../services/Theme';
import { formatSize } from '../utils/UrlUtils';
import { logWarn } from '../utils/Logger';
import { Immersive } from '../services/Immersive';
import { PageScrollers } from '../services/PageScrollers';
import common from '@ohos.app.ability.common';

@Component
export struct DriveBrowser {
  @State clientId: string = '';
  @State authCode: string = '';
  @State authUrl: string = '';
  @State authorized: boolean = false;
  @State files: DriveFile[] = [];
  @State loading: boolean = false;
  @State currentFolderId: string = '';
  @State folderPath: string[] = [];
  @State folderNames: string[] = [];
  @StorageProp('topInsetVp') topInsetVp: number = 48;

  private codeVerifier: string = '';
  /** r751：授权链接生成序号——重复点击/改 Client ID 后旧生成结果作废，
   * 保证页面上的链接与 codeVerifier 永远是同一对 */
  private authUrlRequestSeq: number = 0;
  /** r751：文件夹加载序号——连续刷新/进出目录/退出登录后旧请求作废 */
  private folderRequestSeq: number = 0;

  aboutToAppear(): void {
    // r751：回填上次授权保存的 Client ID（令牌刷新要用，输入框也要显示）
    this.clientId = SettingsStore.getInstance().driveClientId;
    this.authorized = SettingsStore.getInstance().driveAccessToken.length > 0;
    if (this.authorized) {
      this.loadFolder('');
    }
  }




  /** r424：路径行本体（原 build 内联行抽出，代码逐项不变）——根列形态
   * （加载/空态）与 List 首部条目形态共用；作条目时自有横向 padding 与
   * 文件行条目的内边距同为 16、叠加 List padding 后同处 32 内缩，恰与
   * 文件行对齐（旧根列形态路径行在 16、文件行在 32，本就不齐） */
  @Builder
  private drivePathRow() {
    Row({ space: 8 }) {
      if (this.folderPath.length > 0) {
        Button('上级').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 12, right: 12 }).flexShrink(0).onClick(() => {
          this.goUp();
        }).systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)}
      Text(this.folderNames.length > 0 ? this.folderNames.join(' / ') : '根目录')
        .layoutWeight(1)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      Button('刷新').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 12, right: 12 }).flexShrink(0).onClick(() => {
        this.loadFolder(this.currentFolderId);
      }).systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)
    Button('退出登录').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 12, right: 12 }).flexShrink(0).onClick(() => {
        this.logout();
      }).systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)}.width('100%').padding({ left: 16, right: 16, bottom: 8 })
  }

  build(): void {
    Column() {
      // r423：栏高占位（根列顶部，授权表单与文件列表两种状态都让开标题栏）
      // r424：文件列表态改由 List 首部占位承担（见 List 内注），根列占位
      // 只在无 List 的状态（未授权表单 / 加载中 / 空文件夹）渲染
      if (!this.authorized || this.loading || this.files.length === 0) {
        Column().width('100%').height(this.topInsetVp + 56)
      }

      if (!this.authorized) {
        // 授权区（子项统一 12vp 间距，输入框与按钮不再紧贴挤在一起）
        Column({ space: 12 }) {
          Text('先授权 Google Drive').width('100%').textAlign(TextAlign.Start).fontSize(16).fontWeight(FontWeight.Bold)
          Text('在 Google Cloud Console 建一个“桌面应用”类型的 OAuth 客户端，把 Client ID 填进来。')
            .fontSize(13)
            .width('100%').textAlign(TextAlign.Start).fontColor(Theme.muted())
          TextInput({ placeholder: 'OAuth Client ID', text: this.clientId }).width('100%').height(44)
            .onChange((value: string) => {
              this.clientId = value;
            })
          Button('生成授权链接').width('100%').height(44).borderRadius(22).border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(() => {
            this.generateAuthUrl();
          }).systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)
        if (this.authUrl.length > 0) {
            Text('在系统浏览器里打开下面的链接登录 Google，授权后地址栏里的 code 参数就是授权码，复制回来：')
              .width('100%').textAlign(TextAlign.Start)
              .fontSize(13)
              .fontColor(Theme.muted())
            Text(this.authUrl)
              .width('100%').textAlign(TextAlign.Start)
              .fontSize(12)
              .maxLines(3)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Button('在系统浏览器里打开授权链接').width('100%').height(44).borderRadius(22).border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(() => {
              // r751：OAuth 必须走系统浏览器（嵌入式 Web 会被 Google 拒绝授权）
              const ctx = getContext(this) as common.UIAbilityContext;
              const authUrl: string = this.authUrl;
              const showOpenFailed = (): void => {
                promptAction.showToast({ message: '打开系统浏览器失败，请复制授权链接到系统浏览器手动打开' });
              };
              try {
                ctx.startAbility({
                  action: 'ohos.want.action.viewData',
                  entities: ['entity.system.browsable'],
                  uri: authUrl
                }).catch(() => {
                  showOpenFailed();
                });
              } catch (e) {
                showOpenFailed();
              }
            }).systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)
        TextInput({ placeholder: '粘贴授权码（code）', text: this.authCode }).width('100%').height(44)
              .onChange((value: string) => {
                this.authCode = value;
              })
            Button('完成授权').width('100%').height(44).borderRadius(22).border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(() => {
              this.finishAuth();
            }).systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)}
        }.width('100%').padding({ left: 16, right: 16, top: 12, bottom: 12 }).alignItems(HorizontalAlign.Start)
      } else {
        // 文件浏览区：有列表时路径行在 List 首部（随滚动），根列只在
        // 加载/空态渲染——原写法两种形态都渲染，列表态出现两行路径行
        if (this.loading || this.files.length === 0) {
          this.drivePathRow()
        }

        if (this.loading) {
          Text('加载中…').width('100%').textAlign(TextAlign.Center).layoutWeight(1)
        } else if (this.files.length === 0) {
          Text('这个文件夹是空的').width('100%').textAlign(TextAlign.Center).layoutWeight(1)
        } else {
          List({ space: 8, scroller: PageScrollers.driveBrowser }) {
            // r424：栏高占位 + 路径行作 List 首部条目（HomeTab r422
            // 同式）——滚动时路径行随列表滑走、文件行钻到宿主标题栏下
            // 成为渐变模糊的作用面（r423 根列形态实测无此效）
            ListItem() {
              Column().width('100%').height(this.topInsetVp + 56)
            }
            ListItem() {
              this.drivePathRow()
            }
            ForEach(this.files, (file: DriveFile) => {
              ListItem() {
                Row() {
                  Text(file.isFolder ? '📁' : '📄')
                  Column() {
                    Text(file.name)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .fontSize(15)
                    Text(file.isFolder ? '文件夹' : `文件 · ${file.size >= 0 ? formatSize(file.size) : '未知大小'}`)
                      .fontSize(12)
                      .fontColor(Color.Gray)
                  }.layoutWeight(1).alignItems(HorizontalAlign.Start)
                  if (file.isFolder) {
                    Button('进入').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(() => {
                      this.enterFolder(file);
                    }).systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)} else {
                    Button('下载').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(() => {
                      this.downloadFile(file);
                    }).systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)}
                }.width('100%').padding({ left: 16, right: 16, top: 12, bottom: 12 })
              }
            })
          }.layoutWeight(1).padding({ left: 16, right: 16 })
        }
      }
    }.width('100%').height('100%').padding({ bottom: Immersive.navBarHeightVp + 24 })
  }

  /** 生成授权链接（PKCE）。r751：全程局部变量 + 序号守卫，成功后一次性
   * 提交 codeVerifier 与 authUrl；期间重复点击或改 Client ID，旧结果丢弃 */
  private async generateAuthUrl(): Promise<void> {
    const seq: number = ++this.authUrlRequestSeq;
    const clientId: string = this.clientId.trim();
    if (clientId.length === 0) {
      promptAction.showToast({ message: '请先填 OAuth Client ID' });
      return;
    }
    try {
      const verifier: string = await DriveClient.generateCodeVerifier();
      if (seq !== this.authUrlRequestSeq || this.clientId.trim() !== clientId) {
        return;
      }
      if (verifier.length === 0) {
        throw new Error('生成授权校验参数失败');
      }
      const challenge: string = await DriveClient.generateCodeChallenge(verifier);
      if (seq !== this.authUrlRequestSeq || this.clientId.trim() !== clientId) {
        return;
      }
      if (challenge.length === 0) {
        throw new Error('生成授权挑战参数失败');
      }
      const url: string = DriveClient.buildAuthUrl(clientId, challenge);
      if (url.length === 0) {
        throw new Error('生成的授权链接为空');
      }
      if (seq !== this.authUrlRequestSeq || this.clientId.trim() !== clientId) {
        return;
      }
      this.codeVerifier = verifier;
      this.authUrl = url;
    } catch (e) {
      if (seq !== this.authUrlRequestSeq || this.clientId.trim() !== clientId) {
        return;
      }
      logWarn(`生成授权链接失败: ${(e as Error).message}`);
      promptAction.showToast({ message: `生成授权链接失败: ${(e as Error).message}` });
    }
  }

  /** 用授权码换 token */
  private async finishAuth(): Promise<void> {
    const clientId: string = this.clientId.trim();
    const code: string = this.authCode.trim();
    if (clientId.length === 0 || code.length === 0 || this.codeVerifier.length === 0) {
      promptAction.showToast({ message: '请先生成授权链接并粘贴授权码' });
      return;
    }
    const ok: boolean = await DriveClient.exchangeCode(clientId, code, this.codeVerifier);
    if (ok) {
      // r751：持久化 Client ID，令牌过期刷新时不用再填
      SettingsStore.getInstance().driveClientId = clientId;
      await SettingsStore.getInstance().save();
      this.authorized = true;
      this.authUrl = '';
      this.authCode = '';
      promptAction.showToast({ message: 'Drive 授权成功' });
      this.loadFolder('');
    } else {
      promptAction.showToast({ message: '授权失败，请检查 Client ID 和授权码' });
    }
  }

  /** 加载某文件夹。r751：序号守卫 + 成功后统一提交路径/列表，失败回滚
   * 到加载前的目录（不出现新路径配旧列表）；刷新用保存的 driveClientId；
   * 外层 try/catch/finally 保证 loading 必复位 */
  private async loadFolder(folderId: string, targetPath?: string[],
    targetNames?: string[]): Promise<void> {
    if (!this.authorized) {
      return;
    }
    const seq: number = ++this.folderRequestSeq;
    const nextPath: string[] = targetPath ? targetPath.slice() : this.folderPath.slice();
    const nextNames: string[] = targetNames ? targetNames.slice() : this.folderNames.slice();
    this.loading = true;
    try {
      const token: string = SettingsStore.getInstance().driveAccessToken;
      let loaded: DriveFile[];
      try {
        loaded = await DriveClient.listFolder(token, folderId);
      } catch (e) {
        if (seq !== this.folderRequestSeq || !this.authorized) {
          return;
        }
        logWarn(`加载文件夹失败: ${(e as Error).message}`);
        // 令牌可能过期，用保存的 Client ID 刷新一次再重试
        const savedClientId: string = SettingsStore.getInstance().driveClientId.trim();
        if (savedClientId.length === 0) {
          throw e as Error;
        }
        const refreshed: boolean = await DriveClient.refreshAccessToken(savedClientId);
        if (seq !== this.folderRequestSeq || !this.authorized) {
          return;
        }
        if (!refreshed) {
          throw e as Error;
        }
        loaded = await DriveClient.listFolder(
          SettingsStore.getInstance().driveAccessToken, folderId);
      }
      if (seq !== this.folderRequestSeq || !this.authorized) {
        return;
      }
      this.currentFolderId = folderId;
      this.folderPath = nextPath;
      this.folderNames = nextNames;
      this.files = loaded;
    } catch (e) {
      if (seq !== this.folderRequestSeq || !this.authorized) {
        return;
      }
      // 失败不提交新路径，路径与列表仍是旧目录的
      promptAction.showToast({ message: `加载失败: ${(e as Error).message}` });
    } finally {
      if (seq === this.folderRequestSeq) {
        this.loading = false;
      }
    }
  }

  private enterFolder(file: DriveFile): void {
    const path: string[] = this.folderPath.slice();
    const names: string[] = this.folderNames.slice();
    path.push(file.id);
    names.push(file.name);
    this.loadFolder(file.id, path, names);
  }

  private goUp(): void {
    const path: string[] = this.folderPath.slice();
    const names: string[] = this.folderNames.slice();
    path.pop();
    names.pop();
    const parent: string = path.length > 0 ? path[path.length - 1] : '';
    this.loadFolder(parent, path, names);
  }

  /** 下载一个 Drive 文件（带 Authorization 头，认 Drive 身份） */
  private async downloadFile(file: DriveFile): Promise<void> {
    const token: string = SettingsStore.getInstance().driveAccessToken;
    if (token.length === 0) {
      promptAction.showToast({ message: '请先授权' });
      return;
    }
    const headersJson: string = JSON.stringify({ 'Authorization': `Bearer ${token}` });
    try {
      const engine: DownloadEngine = DownloadEngine.getInstance();
      const task = await engine.addTask(DriveClient.downloadUrl(file.id), file.name,
        '', '', headersJson, '', undefined, undefined, getContext(this) as common.UIAbilityContext);
      promptAction.showToast({ message: '已加入下载' });
      // 不 await：任务已进队列，下载过程中的错误由引擎标记并通知，这里不该等几十分钟
      engine.startTask(task.id).catch((e: Error) => {
        logWarn(`下载失败: ${e.message}`);
      });
    } catch (e) {
      logWarn(`下载失败: ${(e as Error).message}`);
      promptAction.showToast({ message: `下载失败: ${(e as Error).message}` });
    }
  }

  private async logout(): Promise<void> {
    // r751：先使在途加载失效，退出后旧请求不再回写列表
    this.folderRequestSeq++;
    await DriveClient.clearAuth();
    this.authorized = false;
    this.files = [];
    this.folderPath = [];
    this.folderNames = [];
    promptAction.showToast({ message: '已退出 Drive 登录' });
  }
}
