/**
 * 文件所在位置（文件夹浏览）页（r751 恢复，第7批分片C）。
 *
 * 参数 dirPath/targetPath/dirLabel：列出目录内容（文件夹在前按
 * 名称、文件按 mtime 倒序），目标文件高亮并自动滚到居中。
 * 目录读不出来（公共目录原始路径无授权等）但目标文件本身可
 * stat 时，退化为只显示目标一条。点文件夹下钻一层；点文件按
 * 类型进内置播放器/图片查看器（队列为同目录同类文件），其余
 * 走系统预览、打不开再走外部应用。
 */
import common from '@ohos.app.ability.common';
import fs from '@ohos.file.fs';
import promptAction from '@ohos.promptAction';
import { filePreview } from '@kit.PreviewKit';
import { ImageQueue, ImageQueueItem } from '../services/ImageQueue';
import { MediaHelper } from '../services/MediaHelper';
import { NavStore } from '../services/NavStore';
import { PlayerQueue, PlayerQueueItem } from '../services/PlayerQueue';
import { Theme } from '../services/Theme';
import { FileKind, FileLister } from '../utils/FileLister';
import { logInfo, logWarn } from '../utils/Logger';
import { formatSize } from '../utils/UrlUtils';

/** 目录里的一条（文件或子文件夹）。 */
class FolderEntry {
  name: string = '';
  path: string = '';
  isDirectory: boolean = false;
  size: number = 0;
  /** 修改时间（毫秒） */
  mtime: number = 0;
  kind: FileKind = FileKind.OTHER;
}

@Component
export struct FolderView {
  /** 宿主传入的目录路径（原 router 参数 dirPath） */
  @Prop dirPathParam: string = '';
  /** 宿主传入的目标文件路径（高亮+定位，可空） */
  @Prop targetPathParam: string = '';
  /** 宿主传入的目录显示名（可空，空则取路径末段） */
  @Prop dirLabelParam: string = '';
  @State entries: FolderEntry[] = [];
  @State loading: boolean = true;
  @State loadFailed: boolean = false;
  /** 状态栏高度（顶栏避让用） */
  @StorageProp('topInsetVp') topInsetVp: number = 48;
  private scroller: Scroller = new Scroller();
  private located: boolean = false;

  aboutToAppear(): void {
    this.load();
  }

  private dirTitle(): string {
    if (this.dirLabelParam.length > 0) {
      return this.dirLabelParam;
    }
    const trimmed: string = this.dirPathParam.replace(new RegExp('/+$'), '');
    const base: string = trimmed.substring(trimmed.lastIndexOf('/') + 1);
    return base.length > 0 ? base : '文件所在位置';
  }

  private async load(): Promise<void> {
    this.loading = true;
    this.loadFailed = false;
    const dir: string = this.dirPathParam.replace(new RegExp('/+$'), '');
    let names: string[] = [];
    try {
      names = await fs.listFile(dir);
    } catch (e) {
      logWarn(`FolderView: listFile 失败 dir=${dir} message=${(e as Error).message}`);
      this.loadFailed = true;
      names = [];
    }
    const list: FolderEntry[] = [];
    if (!this.loadFailed) {
      const stats: Array<fs.Stat | null> = new Array<fs.Stat | null>(names.length).fill(null);
      for (let start: number = 0; start < names.length; start += 8) {
        const jobs: Array<Promise<void>> = [];
        for (let i: number = start; i < Math.min(start + 8, names.length); i++) {
          const idx: number = i;
          jobs.push(fs.stat(`${dir}/${names[idx]}`).then((stat: fs.Stat) => {
            stats[idx] = stat;
          }).catch(() => {}));
        }
        await Promise.all(jobs);
      }
      for (let i: number = 0; i < names.length; i++) {
        const name: string = names[i];
        if (name.startsWith('.')) {
          continue;
        }
        const stat: fs.Stat | null = stats[i];
        if (stat === null) {
          continue;
        }
        const lower: string = name.toLowerCase();
        if (!stat.isDirectory() &&
          ((lower.startsWith('onedm-log-') && lower.endsWith('.txt')) ||
            new RegExp('^openssl-[0-9]+-[0-9]+\\.cnf$').test(lower) ||
            new RegExp('^aria2-[0-9]+-[0-9]+\\.log$').test(lower))) {
          continue;
        }
        const dot: number = name.lastIndexOf('.');
        const ext: string = dot >= 0 ? name.substring(dot + 1).toLowerCase() : '';
        const entry: FolderEntry = new FolderEntry();
        entry.name = name;
        entry.path = `${dir}/${name}`;
        entry.isDirectory = stat.isDirectory();
        entry.size = stat.isDirectory() ? 0 : stat.size;
        entry.mtime = stat.mtime * 1000;
        entry.kind = FileLister.kindOf(ext);
        list.push(entry);
      }
      list.sort((a: FolderEntry, b: FolderEntry) => {
        if (a.isDirectory !== b.isDirectory) {
          return a.isDirectory ? -1 : 1;
        }
        if (a.isDirectory) {
          return a.name.localeCompare(b.name);
        }
        return b.mtime - a.mtime;
      });
    } else if (this.targetPathParam.length > 0) {
      try {
        const stat: fs.Stat = await fs.stat(this.targetPathParam);
        const name: string =
          this.targetPathParam.substring(this.targetPathParam.lastIndexOf('/') + 1);
        const dot: number = name.lastIndexOf('.');
        const ext: string = dot >= 0 ? name.substring(dot + 1).toLowerCase() : '';
        const entry: FolderEntry = new FolderEntry();
        entry.name = name;
        entry.path = this.targetPathParam;
        entry.isDirectory = false;
        entry.size = stat.size;
        entry.mtime = stat.mtime * 1000;
        entry.kind = FileLister.kindOf(ext);
        list.push(entry);
      } catch (e) {
        // 目标也读不到就保持空列表，页面显示读不出来
      }
    }
    this.entries = list;
    this.loading = false;
    logInfo(`FolderView: dir=${dir} entries=${list.length} ` +
      `target=${this.targetPathParam.length > 0 ? '有' : '无'}`);
    this.locateTarget();
  }

  /** 把目标文件滚到列表居中（只定位一次）。 */
  private locateTarget(): void {
    if (this.located || this.targetPathParam.length === 0) {
      return;
    }
    let targetIndex: number = -1;
    for (let i: number = 0; i < this.entries.length; i++) {
      if (this.entries[i].path === this.targetPathParam) {
        targetIndex = i;
        break;
      }
    }
    if (targetIndex < 0) {
      return;
    }
    this.located = true;
    setTimeout(() => {
      try {
        this.scroller.scrollToIndex(targetIndex, false, ScrollAlign.CENTER);
      } catch (e) {
        // 列表还没布局好则放弃定位
      }
    }, 120);
  }

  private onEntryTap(entry: FolderEntry): void {
    if (entry.isDirectory) {
      NavStore.push('FolderView', {
        dirPath: entry.path,
        targetPath: '',
        dirLabel: entry.name
      });
      return;
    }
    this.openFile(entry);
  }

  private async openFile(entry: FolderEntry): Promise<void> {
    if (MediaHelper.isVideoFile(entry.name)) {
      const queue: PlayerQueueItem[] = this.entries
        .filter((it: FolderEntry) => !it.isDirectory && MediaHelper.isVideoFile(it.name))
        .map((it: FolderEntry) => {
          const item: PlayerQueueItem = { filePath: it.path, fileName: it.name };
          return item;
        });
      PlayerQueue.set(queue);
      NavStore.push('VideoPlayer', { filePath: entry.path, fileName: entry.name });
      return;
    }
    if (entry.kind === FileKind.AUDIO) {
      const queue: PlayerQueueItem[] = this.entries
        .filter((it: FolderEntry) => !it.isDirectory && it.kind === FileKind.AUDIO)
        .map((it: FolderEntry) => {
          const item: PlayerQueueItem = { filePath: it.path, fileName: it.name };
          return item;
        });
      PlayerQueue.set(queue);
      NavStore.push('AudioPlayer', { filePath: entry.path, fileName: entry.name });
      return;
    }
    if (MediaHelper.isImageFile(entry.name)) {
      const queue: ImageQueueItem[] = this.entries
        .filter((it: FolderEntry) => !it.isDirectory && MediaHelper.isImageFile(it.name))
        .map((it: FolderEntry) => {
          const item: ImageQueueItem = { filePath: it.path, fileName: it.name };
          return item;
        });
      ImageQueue.set(queue);
      NavStore.push('ImageViewer', { filePath: entry.path, fileName: entry.name });
      return;
    }
    const context: common.UIAbilityContext =
      getContext(this) as common.UIAbilityContext;
    const uri: string = MediaHelper.toDocumentUri(entry.path);
    try {
      if (await filePreview.canPreview(context, uri)) {
        await filePreview.openPreview(context, {
          title: entry.name,
          uri: uri,
          mimeType: MediaHelper.mimeOf(entry.name)
        });
        return;
      }
    } catch (e) {
      // 系统预览不可用则落到外部应用打开
    }
    const ok: boolean = await MediaHelper.openPublicFile(context, entry.path, entry.name);
    if (!ok) {
      promptAction.showToast({ message: '打不开这个文件（没有能打开它的应用）' });
    }
  }

  @Builder
  kindTile(symbol: Resource) {
    Stack() {
      Row() {
        SymbolGlyph(symbol)
          .fontSize(32)
          .fontColor(['#007AFF'])
      }
      .width(56)
      .height(56)
      .borderRadius(12)
      .backgroundColor(Theme.isDark() ? '#262629' : '#E9E9EB')
      .justifyContent(FlexAlign.Center)
    }
    .width(56)
    .height(56)
  }

  @Builder
  entryIcon(entry: FolderEntry) {
    if (entry.isDirectory) {
      this.kindTile($r('sys.symbol.folder_fill'))
    } else if (entry.kind === FileKind.PHOTO) {
      this.kindTile($r('sys.symbol.picture_fill'))
    } else if (entry.kind === FileKind.VIDEO) {
      this.kindTile($r('sys.symbol.video_fill'))
    } else if (entry.kind === FileKind.AUDIO) {
      this.kindTile($r('sys.symbol.music_fill'))
    } else {
      Stack() {
        Row() {
          SymbolGlyph($r('sys.symbol.doc_plaintext_fill'))
            .fontSize(22)
            .fontColor([Theme.muted()])
        }
        .width(56)
        .height(56)
        .borderRadius(12)
        .backgroundColor(Theme.isDark() ? '#262629' : '#E9E9EB')
        .justifyContent(FlexAlign.Center)
      }
      .width(56)
      .height(56)
    }
  }

  build() {
    Column() {
      Column({ space: 2 }) {
        Text(this.dirTitle())
          .fontSize(20)
          .fontWeight(FontWeight.Bold)
          .fontColor(Theme.text())
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.dirPathParam)
          .fontSize(12)
          .fontColor(Theme.muted())
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .alignItems(HorizontalAlign.Start)
      .padding({
        left: 16,
        right: 16,
        top: Math.max(this.topInsetVp, 36) + 12,
        bottom: 8
      })
      .width('100%')

      if (this.loading) {
        Text('加载中…')
          .textAlign(TextAlign.Center)
          .layoutWeight(1)
          .fontColor(Theme.text())
      } else if (this.entries.length === 0) {
        Text(this.loadFailed ? '这个目录读不出来' : '这个目录是空的')
          .textAlign(TextAlign.Center)
          .layoutWeight(1)
          .padding(24)
          .fontColor(Theme.text())
      } else {
        List({ space: 8, scroller: this.scroller }) {
          ForEach(this.entries, (entry: FolderEntry) => {
            ListItem() {
              Row({ space: 12 }) {
                this.entryIcon(entry)
                Column({ space: 4 }) {
                  Text(entry.name)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .fontSize(15)
                    .fontColor(entry.path === this.targetPathParam ?
                      '#007AFF' : Theme.text())
                  Text(entry.isDirectory ? '文件夹' : formatSize(entry.size))
                    .fontSize(13)
                    .fontColor(Theme.muted())
                }
                .layoutWeight(1)
                .alignItems(HorizontalAlign.Start)
                if (entry.isDirectory) {
                  SymbolGlyph($r('sys.symbol.chevron_right'))
                    .fontSize(16)
                    .fontColor([Theme.muted()])
                }
              }
              .padding(12)
              .backgroundColor(entry.path === this.targetPathParam ?
                (Theme.isDark() ? '#1A2B4A' : '#E3EEFF') : Theme.surface())
              .border(entry.path === this.targetPathParam ?
                { width: 1.5, color: '#007AFF' } :
                { width: 0, color: Color.Transparent })
              .borderRadius(12)
              .onClick(() => {
                this.onEntryTap(entry);
              })
            }
          }, (entry: FolderEntry) => `${entry.path}|${entry.size}|${entry.mtime}`)
        }
        .width('100%')
        .layoutWeight(1)
        .padding({ left: 16, right: 16, bottom: 16 })
        .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(Theme.background())
  }
}
