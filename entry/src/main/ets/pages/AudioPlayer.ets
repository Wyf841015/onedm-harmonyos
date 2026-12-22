/**
 * 内置音乐播放页（r751 恢复，第7批分片C）。
 *
 * 参数 filePath/fileName，队列认领 PlayerQueue（入口页写入，
 * 认领不到退化单条），播放本体在 AudioPlayerService 单例：
 * 离开页面只退订不停止，后台继续播。进度条拖动时 scrubbing
 * 冻结位置刷新，松手才 seek。播放出错弹「使用其他应用打开」。
 */
import common from '@ohos.app.ability.common';
import promptAction from '@ohos.promptAction';
import { AudioPlayerService, AudioPlayerSnapshot, AudioQueueItem } from '../services/AudioPlayerService';
import { MediaHelper } from '../services/MediaHelper';
import { PlayerQueue, PlayerQueueItem } from '../services/PlayerQueue';
import { Theme } from '../services/Theme';
import { GlassConfirmDialog } from '../components/GlassDialog';
import { logInfo } from '../utils/Logger';

@Component
export struct AudioPlayer {
  /** 宿主传入的文件路径（原 router 参数 filePath） */
  @Prop filePathParam: string = '';
  /** 宿主传入的文件名（标题显示用） */
  @Prop fileNameParam: string = '';
  @State fileName: string = '';
  @State filePath: string = '';
  @State playing: boolean = false;
  @State positionMs: number = 0;
  @State durationMs: number = 0;
  @State queueIndex: number = 0;
  @State queueLength: number = 0;
  @State errorText: string = '';
  /** 状态栏高度（顶栏避让用） */
  @StorageProp('topInsetVp') topInsetVp: number = 48;
  /** 拖进度条中：冻结服务的位置刷新，松手才 seek */
  private scrubbing: boolean = false;
  private externalOpenController: CustomDialogController | null = null; // r824 真材质确认窗

  private stateListener: (snapshot: AudioPlayerSnapshot) => void =
    (snapshot: AudioPlayerSnapshot) => {
      if (snapshot.fileName.length > 0) {
        this.fileName = snapshot.fileName;
      }
      this.filePath = snapshot.filePath;
      this.playing = snapshot.playing;
      if (!this.scrubbing) {
        this.positionMs = snapshot.positionMs;
      }
      this.durationMs = snapshot.durationMs;
      this.queueIndex = snapshot.queueIndex;
      this.queueLength = snapshot.queueLength;
      if (snapshot.error.length > 0 && snapshot.error !== this.errorText) {
        this.errorText = snapshot.error;
        this.offerExternalOpen();
      } else if (snapshot.error.length === 0) {
        this.errorText = '';
      }
    };

  aboutToAppear(): void {
    this.filePath = this.filePathParam;
    this.fileName = this.fileNameParam.length > 0 ? this.fileNameParam :
      (this.filePath.split('/').pop() ?? '');
    const held: PlayerQueueItem[] = PlayerQueue.get();
    const idx: number = held.findIndex(
      (it: PlayerQueueItem) => it.filePath === this.filePath);
    let queue: AudioQueueItem[];
    if (idx >= 0) {
      queue = held.map((it: PlayerQueueItem) => {
        const item: AudioQueueItem = new AudioQueueItem();
        item.filePath = it.filePath;
        item.fileName = it.fileName;
        return item;
      });
    } else {
      const item: AudioQueueItem = new AudioQueueItem();
      item.filePath = this.filePath;
      item.fileName = this.fileName;
      queue = [item];
    }
    AudioPlayerService.getInstance().subscribe(this.stateListener);
    AudioPlayerService.getInstance().open(queue, idx >= 0 ? idx : 0).catch(() => {});
    logInfo(`音乐播放页打开: ${this.fileName} 队列${queue.length}条`);
  }

  aboutToDisappear(): void {
    AudioPlayerService.getInstance().unsubscribe(this.stateListener);
  }

  /** 播放出错时询问是否用其他应用打开。 */
  private offerExternalOpen(): void {
    // r824：改真材质确认窗（系统 showDialog 实底无沉浸光感）
    this.externalOpenController?.close();
    this.externalOpenController = new CustomDialogController({
      builder: GlassConfirmDialog({
        title: '无法播放此音频',
        message: '当前文件格式可能不受支持或文件已损坏，是否使用其他应用打开？',
        cancelText: '取消',
        confirmText: '使用其他应用打开',
        confirmColor: '#007AFF',
        onConfirm: () => {
          MediaHelper.openPublicFile(
            getContext(this) as common.UIAbilityContext, this.filePath, this.fileName)
            .then((ok: boolean) => {
              if (!ok) {
                promptAction.showToast({ message: '打不开这个文件（没有能打开它的应用）' });
              }
            });
        }
      }),
      alignment: DialogAlignment.Center,
      keyboardAvoidMode: KeyboardAvoidMode.NONE,
      openAnimation: { duration: 0 },
      closeAnimation: { duration: 0 },
      autoCancel: true,
      onWillDismiss: (action: DismissDialogAction) => { if (action.reason === DismissReason.PRESS_BACK) { action.dismiss(); } },
      customStyle: false,
      backgroundColor: Color.Transparent,
      cornerRadius: 24,
      width: '92%',
      maskColor: 'rgba(0, 0, 0, 0.22)',
      backgroundBlurStyle: Theme.dialogBlurStyle(),
      systemMaterial: Theme.materialOrFallback()
    });
    this.externalOpenController.open();
  }

  /** 毫秒格式化为 m:ss / h:mm:ss。 */
  private fmt(ms: number): string {
    const totalSec: number = Math.max(0, Math.floor(ms / 1000));
    const hours: number = Math.floor(totalSec / 3600);
    const minutes: number = Math.floor((totalSec % 3600) / 60);
    const seconds: number = totalSec % 60;
    const minText: string = minutes < 10 ? `0${minutes}` : `${minutes}`;
    const secText: string = seconds < 10 ? `0${seconds}` : `${seconds}`;
    return hours > 0 ? `${hours}:${minText}:${secText}` : `${minutes}:${secText}`;
  }

  @Builder
  controlButton(symbol: Resource, size: number, enabled: boolean,
    onClick: () => void) {
    Button() {
      SymbolGlyph(symbol)
        .fontSize(size)
        .fontColor([enabled ? Theme.text() : Theme.muted()])
    }
    .type(ButtonType.Circle)
    .width(56)
    .height(56)
    .backgroundColor(Color.Transparent)
    .enabled(enabled)
    .onClick(onClick)
  }

  build() {
    Column() {
      Row() {
        Text('音乐播放')
          .fontSize(17)
          .fontWeight(FontWeight.Medium)
          .fontColor(Theme.text())
          .layoutWeight(1)
          .textAlign(TextAlign.Center)
      }
      .width('100%')
      .padding({ left: 10, right: 10, top: Math.max(this.topInsetVp, 24) + 6, bottom: 8 })

      Blank()

      Stack() {
        Row() {
          SymbolGlyph($r('sys.symbol.music_fill'))
            .fontSize(96)
            .fontColor(['#007AFF'])
        }
        .width(200)
        .height(200)
        .borderRadius(24)
        .backgroundColor(Theme.surface())
        /* r819 内容区假挂载删，统一玻璃回落 */
        .backgroundEffect(Theme.glassEffect())
        .justifyContent(FlexAlign.Center)
      }
      .width(200)
      .height(200)

      Text(this.fileName)
        .fontSize(18)
        .fontWeight(FontWeight.Medium)
        .fontColor(Theme.text())
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .textAlign(TextAlign.Center)
        .padding({ left: 32, right: 32, top: 28 })

      if (this.queueLength > 1) {
        Text(`${this.queueIndex + 1} / ${this.queueLength}`)
          .fontSize(13)
          .fontColor(Theme.muted())
          .margin({ top: 6 })
      }

      Blank()

      Row({ space: 10 }) {
        Text(this.fmt(this.positionMs))
          .fontSize(13)
          .fontColor(Theme.muted())
        Slider({
          value: this.positionMs,
          min: 0,
          max: Math.max(this.durationMs, 1),
          step: 1000
        })
          .layoutWeight(1)
          .trackColor(Theme.isDark() ? 'rgba(255, 255, 255, 0.3)' : 'rgba(0, 0, 0, 0.15)')
          .selectedColor('#007AFF')
          .blockColor('#007AFF')
          .enabled(this.durationMs > 0)
          .onChange((value: number, mode: SliderChangeMode) => {
            if (mode === SliderChangeMode.Begin || mode === SliderChangeMode.Moving) {
              this.scrubbing = true;
              this.positionMs = value;
            } else if (mode === SliderChangeMode.End || mode === SliderChangeMode.Click) {
              this.scrubbing = false;
              AudioPlayerService.getInstance().seekTo(value);
            }
          })
        Text(this.fmt(this.durationMs))
          .fontSize(13)
          .fontColor(Theme.muted())
      }
      .width('100%')
      .padding({ left: 24, right: 24 })

      Row({ space: 24 }) {
        this.controlButton($r('sys.symbol.backward_end_fill'), 28,
          this.queueIndex > 0, () => {
            AudioPlayerService.getInstance().previous().catch(() => {});
          })
        Button() {
          SymbolGlyph(this.playing ? $r('sys.symbol.pause_fill') :
            $r('sys.symbol.play_fill'))
            .fontSize(40)
            .fontColor([Color.White])
        }
        .type(ButtonType.Circle)
        .width(72)
        .height(72)
        .backgroundColor('#007AFF')
        .onClick(() => {
          AudioPlayerService.getInstance().togglePlay().catch(() => {});
        })
        this.controlButton($r('sys.symbol.forward_end_fill'), 28,
          this.queueIndex + 1 < this.queueLength, () => {
            AudioPlayerService.getInstance().next().catch(() => {});
          })
      }
      .justifyContent(FlexAlign.Center)
      .width('100%')
      .padding({ top: 16, bottom: 48 })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(Theme.background())
  }
}
