/**
 * Aria2 设置页（r253）
 * 分组与默认值照搬奇妙下载实测能下通的那套参数。改完即保存，下一次 Aria2 下载就用新值。
 * check-certificate 不放出来（C++ 里硬编码 false）。
 */
import promptAction from '@ohos.promptAction';
import { SettingsStore } from '../services/SettingsStore';
import { Theme } from '../services/Theme';
import { Immersive } from '../services/Immersive';
import { PageScrollers } from '../services/PageScrollers';
import { logWarn } from '../utils/Logger';
import { calcMenuWidth } from '../utils/MenuWidth';

/** 文本/数字编辑弹窗（点行右侧的值打开，输完点保存） */
@CustomDialog
struct Aria2EditDialog {
  controller?: CustomDialogController;
  title: string = '';
  value: string = '';
  isNumber: boolean = true;
  onSave: (text: string) => void = () => {};
  onDismiss: () => void = () => {};
  @State local: string = '';

  aboutToAppear(): void {
    this.local = this.value;
  }

  aboutToDisappear(): void {
    this.onDismiss();
  }

  build() {
    Column({ space: 8 }) {
      Text(this.title).fontSize(18).fontWeight(FontWeight.Bold).fontColor(Theme.text()).width('100%').textAlign(TextAlign.Start)
      TextInput({ text: this.local, placeholder: this.value }).backgroundColor(Theme.inputBg()).height(44).borderRadius(22)
        .padding({ left: 16, right: 16 })
        .type(this.isNumber ? InputType.Number : InputType.Normal)
        .onChange((v: string) => {
          this.local = v;
        })
      Row({ space: 12 }) {
        Button('保存').border({ width: 1, color: Theme.controlBorder() }).layoutWeight(1).height(48).borderRadius(24).fontSize(15)
          /* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.dialogBtnBg()) /* r821 弹窗按钮白底 */.fontColor(Theme.text()).focusable(false)
          .onClick(() => {
            this.onSave(this.local);
          })
      }.width('100%')
    }.padding(16).width('100%')
  }
}

/** 单选弹窗（文件预分配方式：选中只靠蓝字） */
@CustomDialog
struct Aria2OptionDialog {
  controller?: CustomDialogController;
  title: string = '';
  items: string[] = [];
  current: string = '';
  onPick: (item: string) => void = () => {};
  onDismiss: () => void = () => {};

  aboutToDisappear(): void {
    this.onDismiss();
  }

  build() {
    Column({ space: 0 }) {
      ForEach(this.items, (item: string) => {
        Row() {
          Text(item).fontSize(16).layoutWeight(1).maxLines(1)
            .fontColor(item === this.current ? '#007AFF' : Theme.text())
          if (item === this.current) {
            SymbolGlyph($r('sys.symbol.checkmark')).fontSize(16).fontColor(['#007AFF'])
          }
        }.width('100%').height(44).padding({ left: 14, right: 14 }).borderRadius(12)
        .backgroundColor(item === this.current ? (Theme.isDark() ? 'rgba(10,132,255,0.24)' : 'rgba(0,122,255,0.12)') : Color.Transparent)
        .onClick(() => { this.onPick(item); })
      })
    }.padding(6).width('100%')
  }
}

/** r288 A6：HdsNavigation 目标页（原生标题栏给标题，返回走导航栈），不再是 @Entry 路由页 */
@Component
export struct Aria2Settings {
  @State maxConcurrent: number = 5;
  @State maxConnectionPerServer: number = 16;
  @State split: number = 16;
  @State minSplitSizeMB: number = 4;
  @State maxOverallDownloadLimitKBps: number = 0;
  @State maxDownloadLimitKBps: number = 0;
  @State continueDownload: boolean = true;
  @State fileAllocation: string = 'none';
  @State diskCacheMB: number = 16;
  @State userAgent: string = 'Transmission/2.94';
  @State connectTimeoutSec: number = 60;
  @State timeoutSec: number = 60;
  @State maxTries: number = 5;
  @State retryWaitSec: number = 3;
  @StorageProp('topInsetVp') topInsetVp: number = 48;

  private editController: CustomDialogController | null = null;
  private optionController: CustomDialogController | null = null;
  private allocAnchor: number[] = []; // r780

  aboutToAppear(): void {
    const s: SettingsStore = SettingsStore.getInstance();
    this.maxConcurrent = s.aria2MaxConcurrent;
    this.maxConnectionPerServer = s.aria2MaxConnectionPerServer;
    this.split = s.aria2Split;
    this.minSplitSizeMB = s.aria2MinSplitSizeMB;
    this.maxOverallDownloadLimitKBps = s.aria2MaxOverallDownloadLimitKBps;
    this.maxDownloadLimitKBps = s.aria2MaxDownloadLimitKBps;
    this.continueDownload = s.aria2Continue;
    this.fileAllocation = s.aria2FileAllocation;
    this.diskCacheMB = s.aria2DiskCacheMB;
    this.userAgent = s.aria2UserAgent;
    this.connectTimeoutSec = s.aria2ConnectTimeoutSec;
    this.timeoutSec = s.aria2TimeoutSec;
    this.maxTries = s.aria2MaxTries;
    this.retryWaitSec = s.aria2RetryWaitSec;
  }

  /** 改完即落盘（Settings.ets 的 autoSave 同款做法） */
  private apply(): void {
    const s: SettingsStore = SettingsStore.getInstance();
    s.aria2MaxConcurrent = this.maxConcurrent;
    s.aria2MaxConnectionPerServer = this.maxConnectionPerServer;
    s.aria2Split = this.split;
    s.aria2MinSplitSizeMB = this.minSplitSizeMB;
    s.aria2MaxOverallDownloadLimitKBps = this.maxOverallDownloadLimitKBps;
    s.speedLimitKBps = this.maxOverallDownloadLimitKBps; // r938 同步原生限速
    s.aria2MaxDownloadLimitKBps = this.maxDownloadLimitKBps;
    s.aria2Continue = this.continueDownload;
    s.aria2FileAllocation = this.fileAllocation;
    s.aria2DiskCacheMB = this.diskCacheMB;
    s.aria2UserAgent = this.userAgent;
    s.aria2ConnectTimeoutSec = this.connectTimeoutSec;
    s.aria2TimeoutSec = this.timeoutSec;
    s.aria2MaxTries = this.maxTries;
    s.aria2RetryWaitSec = this.retryWaitSec;
    s.save().catch((e: Error) => {
      logWarn(`保存 Aria2 设置失败: ${e.message}`);
      // r751（审查表 Aria2Settings:138 ✅）：保存失败要让用户知道，不能只记日志
      promptAction.showToast({ message: 'Aria2 设置保存失败，请重试' });
    });
  }

  /** 数字行：点开弹窗输入，非法输入回落默认值，超范围夹到边界 */
  private editNumber(title: string, current: number, min: number, max: number,
    fallback: number, set: (v: number) => void): void {
    this.editController = new CustomDialogController({
      builder: Aria2EditDialog({
        title: title,
        value: `${current}`,
        isNumber: true,
        onSave: (text: string) => {
          const n: number = parseInt(text, 10);
          const v: number = isNaN(n) ? fallback : Math.min(max, Math.max(min, n));
          set(v);
          this.apply();
          this.editController?.close();
        },
        onDismiss: () => {}
      }),
      alignment: DialogAlignment.Center,
      // 弹窗位置固定：不随键盘起落避让位移（开始嗅探收键盘后不跳变）
      keyboardAvoidMode: KeyboardAvoidMode.NONE,
      openAnimation: { duration: 0 },
      closeAnimation: { duration: 0 },
      autoCancel: true,
      onWillDismiss: (action: DismissDialogAction) => { if (action.reason === DismissReason.PRESS_BACK) { action.dismiss(); } }, // r778：侧滑/返回关闭，点空白不关
      customStyle: false,
      backgroundColor: Color.Transparent,
      cornerRadius: 24,
      width: '92%',
      maskColor: 'rgba(0, 0, 0, 0.22)',
      backgroundBlurStyle: Theme.dialogBlurStyle(), // r822 所有弹窗统一模糊背景
      systemMaterial: Theme.materialOrFallback()
    });
    this.editController.open();
  }

  /** User-Agent 行：点开弹窗输入，空着回落默认值 */
  private editUserAgent(): void {
    this.editController = new CustomDialogController({
      builder: Aria2EditDialog({
        title: 'User-Agent',
        value: this.userAgent,
        isNumber: false,
        onSave: (text: string) => {
          const v: string = text.trim();
          this.userAgent = v.length > 0 ? v : 'Transmission/2.94';
          this.apply();
          this.editController?.close();
        },
        onDismiss: () => {}
      }),
      alignment: DialogAlignment.Center,
      // 弹窗位置固定：不随键盘起落避让位移（开始嗅探收键盘后不跳变）
      keyboardAvoidMode: KeyboardAvoidMode.NONE,
      openAnimation: { duration: 0 },
      closeAnimation: { duration: 0 },
      autoCancel: true,
      onWillDismiss: (action: DismissDialogAction) => { if (action.reason === DismissReason.PRESS_BACK) { action.dismiss(); } }, // r778：侧滑/返回关闭，点空白不关
      customStyle: false,
      backgroundColor: Color.Transparent,
      cornerRadius: 24,
      width: '92%',
      maskColor: 'rgba(0, 0, 0, 0.22)',
      backgroundBlurStyle: Theme.dialogBlurStyle(), // r822 所有弹窗统一模糊背景
      systemMaterial: Theme.materialOrFallback()
    });
    this.editController.open();
  }

  /** 文件预分配方式：点开单选（none / prealloc / falloc） */
  private editFileAllocation(): void {
    const a: number[] = this.allocAnchor;
    const anchored: boolean = a.length === 4;
    const menuW: number = calcMenuWidth(['none', 'prealloc', 'falloc'], true); // r781：按文字自适应宽
    this.optionController = new CustomDialogController({
      builder: Aria2OptionDialog({
        title: '文件预分配方式',
        items: ['none', 'prealloc', 'falloc'],
        current: this.fileAllocation,
        onPick: (item: string) => {
          this.fileAllocation = item;
          this.apply();
          this.optionController?.close();
        },
        onDismiss: () => {}
      }),
      alignment: anchored ? DialogAlignment.TopStart : DialogAlignment.Center,
      offset: anchored ? { dx: Math.max(8, a[0] + a[2] - menuW), dy: a[1] + a[3] + 8 - this.topInsetVp } : { dx: 0, dy: 0 },
      keyboardAvoidMode: KeyboardAvoidMode.NONE,
      openAnimation: { duration: 0 },
      closeAnimation: { duration: 0 },
      autoCancel: true, // r778：纯菜单/单选无取消钮，点空白关闭
      customStyle: false,
      backgroundColor: Color.Transparent,
      cornerRadius: 16,
      width: menuW, // r781：按文字自适应宽
      maskColor: 'rgba(0, 0, 0, 0.22)',
      backgroundBlurStyle: Theme.dialogBlurStyle(), // r822 所有弹窗统一模糊背景
      systemMaterial: Theme.materialOrFallback()
    });
    this.optionController.open();
  }

  build(): void {
    Scroll(PageScrollers.aria2Settings) {
      Column() {
        // r423：栏高占位（topInsetVp + 56）
        Column().width('100%').height(this.topInsetVp + 56)
        Text('并发与分片') // r873.fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text())
          .width('100%').textAlign(TextAlign.Center).padding({ top: 20, bottom: 8 })
        Column() {
          this.valueRow('最大同时下载数', `${this.maxConcurrent}`, () => {
            this.editNumber('最大同时下载数', this.maxConcurrent, 1, 10, 5, (v: number) => {
              this.maxConcurrent = v;
            });
          })
          this.valueRow('单服务器最大连接数', `${this.maxConnectionPerServer}`, () => {
            this.editNumber('单服务器最大连接数', this.maxConnectionPerServer, 1, 16, 16, (v: number) => {
              this.maxConnectionPerServer = v;
            });
          })
          this.valueRow('单任务最大线程数', `${this.split}`, () => {
            this.editNumber('单任务最大线程数', this.split, 1, 16, 16, (v: number) => {
              this.split = v;
            });
          })
          this.valueRow('最小分片大小', `${this.minSplitSizeMB.toFixed(2)} MB`, () => {
            this.editNumber('最小分片大小（MB）', this.minSplitSizeMB, 1, 100, 4, (v: number) => {
              this.minSplitSizeMB = v;
            });
          })
        }.padding(12).backgroundColor(Theme.surface()).borderRadius(8).alignItems(HorizontalAlign.Start)

        Text('限速与续传').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text())
          .width('100%').textAlign(TextAlign.Center).padding({ top: 20, bottom: 8 })
        Column() {
          this.valueRow('全局最大下载速度', this.maxOverallDownloadLimitKBps === 0 ? '不限制' : `${this.maxOverallDownloadLimitKBps} KB/s`, () => {
            this.editNumber('全局最大下载速度（KB/s，0 = 不限制）', this.maxOverallDownloadLimitKBps, 0, 1000000, 0, (v: number) => {
              this.maxOverallDownloadLimitKBps = v;
            });
          })
          this.valueRow('单任务最大下载速度', this.maxDownloadLimitKBps === 0 ? '不限制' : `${this.maxDownloadLimitKBps} KB/s`, () => {
            this.editNumber('单任务最大下载速度（KB/s，0 = 不限制）', this.maxDownloadLimitKBps, 0, 1000000, 0, (v: number) => {
              this.maxDownloadLimitKBps = v;
            });
          })
          this.toggleRow('断点续传', this.continueDownload, (v: boolean) => {
            this.continueDownload = v;
          })
          Text('存储').fontSize(15).fontWeight(FontWeight.Bold).fontColor(Theme.text()).padding({ top: 12, bottom: 4 })
          this.valueRow('文件预分配方式', this.fileAllocation, () => {
            this.editFileAllocation();
          })
          this.valueRow('磁盘缓存', `${this.diskCacheMB.toFixed(2)} MB`, () => {
            this.editNumber('磁盘缓存（MB）', this.diskCacheMB, 0, 64, 16, (v: number) => {
              this.diskCacheMB = v;
            });
          })
        }.padding(12).backgroundColor(Theme.surface()).borderRadius(8).alignItems(HorizontalAlign.Start)

        Text('网络与重试').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text())
          .width('100%').textAlign(TextAlign.Center).padding({ top: 20, bottom: 8 })
        Column() {
          this.valueRow('连接超时时间', `${this.connectTimeoutSec} 秒`, () => {
            this.editNumber('连接超时时间（秒）', this.connectTimeoutSec, 10, 300, 60, (v: number) => {
              this.connectTimeoutSec = v;
            });
          })
          this.valueRow('下载超时时间', `${this.timeoutSec} 秒`, () => {
            this.editNumber('下载超时时间（秒）', this.timeoutSec, 10, 600, 60, (v: number) => {
              this.timeoutSec = v;
            });
          })
          this.valueRow('最大重试次数', `${this.maxTries}`, () => {
            this.editNumber('最大重试次数（0 = 不限制）', this.maxTries, 0, 20, 5, (v: number) => {
              this.maxTries = v;
            });
          })
          this.valueRow('重试等待时间', `${this.retryWaitSec} 秒`, () => {
            this.editNumber('重试等待时间（秒）', this.retryWaitSec, 0, 60, 3, (v: number) => {
              this.retryWaitSec = v;
            });
          })
          Text('身份标识').fontSize(15).fontWeight(FontWeight.Bold).fontColor(Theme.text()).padding({ top: 12, bottom: 4 })
          this.valueRow('User-Agent', this.userAgent, () => {
            this.editUserAgent();
          })
        }.padding(12).backgroundColor(Theme.surface()).borderRadius(8).alignItems(HorizontalAlign.Start)
      }.padding({ left: 16, right: 16, bottom: Immersive.navBarHeightVp + 24 }).backgroundColor(Theme.background())
    }.width('100%').height('100%').backgroundColor(Theme.background())
  }

  /** 一行“文字 + 当前值 + ›”，点开改（Settings.ets 的 toggleRow 同款结构） */
  @Builder
  valueRow(label: string, valueText: string, onTap: () => void) {
    Column() {
      Row() {
        Text(label).layoutWeight(1).fontColor(Theme.text())
        Text(valueText).fontColor(Theme.muted()).maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis }).constraintSize({ maxWidth: 180 })
        Text('›').fontSize(20).fontColor(Theme.muted())
      }.padding({ top: 6, bottom: 6 }).onClick(() => {
        onTap();
      }).onAreaChange((oldArea: Area, newArea: Area) => {
        if (label === '文件预分配方式') {
          const pos: Position | undefined = newArea.globalPosition;
          if (pos) { this.allocAnchor = [Number(pos.x) || 0, Number(pos.y) || 0, Number(newArea.width) || 0, Number(newArea.height) || 0]; }
        }
      })
      Divider().strokeWidth(0.5).color('rgba(128,128,128,0.18)')
    }
  }

  /** 一行“文字 + 开关”（Settings.ets 的 toggleRow 同款） */
  @Builder
  toggleRow(label: string, value: boolean, onChange: (v: boolean) => void) {
    Column() {
      Row() {
        Text(label).layoutWeight(1).fontColor(Theme.text())
        Toggle({ type: ToggleType.Switch, isOn: value })
          .onChange((v: boolean) => {
            onChange(v);
            this.apply();
          })
      }.padding({ top: 6, bottom: 6 })
      Divider().strokeWidth(0.5).color('rgba(128,128,128,0.18)')
    }
  }
}
