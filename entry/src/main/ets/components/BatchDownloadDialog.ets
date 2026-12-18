import promptAction from '@ohos.promptAction';
import { ExternalDownloadItem } from '../services/ExternalDownloadItem';
import { Theme } from '../services/Theme';

/** 外部批量下载目录：用户勾选要下载的条目，确认后再入队 */
@CustomDialog
export struct BatchDownloadDialog {
  controller?: CustomDialogController;
  items: ExternalDownloadItem[] = [];
  onConfirm: (selected: ExternalDownloadItem[]) => void = () => {};
  onDismiss: () => void = () => {};
  @State selected: boolean[] = [];

  aboutToAppear(): void {
    const flags: boolean[] = [];
    for (let i: number = 0; i < this.items.length; i++) {
      flags.push(true);
    }
    this.selected = flags;
  }

  aboutToDisappear(): void {
    this.onDismiss();
  }

  private toggle(index: number, value: boolean): void {
    const next: boolean[] = this.selected.slice();
    next[index] = value;
    this.selected = next;
  }

  private selectedCount(): number {
    let count: number = 0;
    for (let i: number = 0; i < this.selected.length; i++) {
      if (this.selected[i]) { count++; }
    }
    return count;
  }

  private toggleAll(value: boolean): void {
    const next: boolean[] = [];
    for (let i: number = 0; i < this.items.length; i++) {
      next.push(value);
    }
    this.selected = next;
  }

  private confirm(): void {
    const chosen: ExternalDownloadItem[] = [];
    for (let i: number = 0; i < this.items.length; i++) {
      if (i < this.selected.length && this.selected[i]) {
        chosen.push(this.items[i]);
      }
    }
    if (chosen.length === 0) {
      promptAction.showToast({ message: '请至少选择一项' });
      return;
    }
    this.controller?.close();
    this.onConfirm(chosen);
  }

  build() {
    Column({ space: 10 }) {
      Text('解析目录')
        .fontSize(18)
        .fontWeight(FontWeight.Bold)
        .fontColor(Theme.text())
      Text(`共 ${this.items.length} 项，已选 ${this.selectedCount()} 项`)
        .fontSize(13)
        .fontColor(Theme.muted())
      Row({ space: 8 }) {
        Checkbox({ name: 'select_all', group: 'batch_download' })
          .select(this.selectedCount() === this.items.length && this.items.length > 0)
          .onChange((value: boolean) => {
            this.toggleAll(value);
          })
        Text('全选')
          .fontSize(14)
          .fontColor(Theme.text())
      }
      .width('100%')
      .padding({ left: 4, right: 4 })

      List({ space: 4 }) {
        ForEach(this.items, (item: ExternalDownloadItem, index: number) => {
          ListItem() {
            Row({ space: 8 }) {
              Checkbox({ name: `item_${index}`, group: 'batch_download' })
                .select(index < this.selected.length ? this.selected[index] : false)
                .onChange((value: boolean) => {
                  this.toggle(index, value);
                })
              Column({ space: 2 }) {
                Text(item.fileName.length > 0 ? item.fileName : ('第 ' + (index + 1) + ' 项'))
                  .fontSize(14)
                  .fontColor(Theme.text())
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                Text(item.url)
                  .fontSize(11)
                  .fontColor(Theme.muted())
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)
            }
            .width('100%')
            .padding({ top: 4, bottom: 4 })
          }
        }, (item: ExternalDownloadItem, index: number): string => `${index}_${item.url}`)
      }
      .width('100%')
      .height(Math.min(Math.max(this.items.length * 56, 140), 360))
      .scrollBar(BarState.Auto)

      Row({ space: 10 }) {
        Button('取消')
          .layoutWeight(1)
          .height(44)
          .borderRadius(22)
          .backgroundColor(Theme.isDark() ? '#2C2C2E' : '#E5E5EA')
          .fontColor(Theme.text())
          .onClick(() => {
            this.controller?.close();
          })
        Button(`确定下载 (${this.selectedCount()})`)
          .layoutWeight(1)
          .height(44)
          .borderRadius(22)
          .backgroundColor(Theme.accent())
          .fontColor('#FFFFFF')
          .onClick(() => {
            this.confirm();
          })
      }
      .width('100%')
      .margin({ top: 6 })
    }
    .padding(16)
    .width('100%')
  }
}
