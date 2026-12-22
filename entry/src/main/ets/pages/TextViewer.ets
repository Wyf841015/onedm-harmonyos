/**
 * 文本查看器（原创实现）
 * 对应原 1DM 的 TextViewerActivity：查看下载好的文本文件（.txt/.srt/.vtt/.log/.md/.json 等），
 * 全文搜索（匹配计数、高亮、上一个/下一个）、6 档字号、换行开关、另存为 .html。
 * 从下载列表点“查看”进来，参数 filePath（完整路径）。
 */
import promptAction from '@ohos.promptAction';
import common from '@ohos.app.ability.common';
import fs from '@ohos.file.fs';
import util from '@ohos.util';
import { Theme } from '../services/Theme';
import { MediaHelper } from '../services/MediaHelper';
import { Immersive } from '../services/Immersive';
import { readFully } from '../utils/FsIo';

/** 一段文本：是否匹配搜索词 */
interface TextSeg {
  text: string;
  match: boolean;
}

const FONT_SIZES: number[] = [10, 14, 18, 22, 26, 30];

@Component
export struct TextViewer {
  /** 宿主传入的文件路径（r288 A6：原 router 参数 filePath；页眉是文件名+另存为的
   * 复合形态，宿主隐藏原生标题栏、页眉保持原样，返回走导航栈） */
  @Prop filePathParam: string = '';
  @State filePath: string = '';
  @State fileName: string = '';
  @State content: string = '';
  @State loading: boolean = true;
  /** r751：预览读取失败（另存为禁用）/ 预览被 512KB 截断（导出读完整原文件） */
  @State loadFailed: boolean = false;
  @State truncated: boolean = false;
  @State query: string = '';
  @State searchToggleOn: boolean = false; // r825 Toggle 真材质宿主
  @State fontSizeIdx: number = 1;
  @State wrap: boolean = true;
  /** 当前定位到的匹配序号（0 起） */
  @State currentMatch: number = 0;
  /** r751：按行分段渲染（List 虚拟化）+ 匹配位置缓存（行号/段号） */
  @State matchLines: number[] = [];
  @State matchSegments: number[] = [];
  @State lines: string[] = [];
  private previewMaxBytes: number = 512 * 1024;
  private exportMaxBytes: number = 16 * 1024 * 1024;
  private exportChunkBytes: number = 1024 * 1024;
  private lineScroller: Scroller = new Scroller();

  aboutToAppear(): void {
    this.filePath = this.filePathParam;
    this.fileName = this.filePath.split('/').pop() ?? '';
    this.loadFile();
    this.lines = this.content.split('\n');
    this.rebuildMatches();
  }

  private loadFile(): void {
    if (this.filePath.length === 0) {
      this.content = '未指定文件';
      this.loadFailed = true;
      this.loading = false;
      return;
    }
    try {
      const file: fs.File = fs.openSync(this.filePath, fs.OpenMode.READ_ONLY);
      try {
        const stat: fs.Stat = fs.statSync(this.filePath);
        // 只读前 512KB 预览，太大不全读（导出时另读完整原文件）
        const len: number = Math.min(stat.size, this.previewMaxBytes);
        const buf: ArrayBuffer = new ArrayBuffer(len);
        const read: number = len > 0 ? readFully(file.fd, buf, len, 0) : 0;
        if (read !== len) {
          throw new Error('文件读取不完整');
        }
        this.content = new util.TextDecoder().decodeToString(new Uint8Array(buf));
        this.truncated = stat.size > len;
        if (this.truncated) {
          this.content += '\n\n……（文件太大，只显示前 512KB）';
        }
      } finally {
        fs.closeSync(file);
      }
    } catch (e) {
      this.loadFailed = true;
      this.truncated = false;
      this.content = `读文件失败: ${(e as Error).message || ''}`;
    }
    this.loading = false;
  }

  /** r751：重建匹配缓存（每个匹配所在行号+段号），计数/定位/当前高亮共用 */
  private rebuildMatches(): void {
    const matchLines: number[] = [];
    const matchSegments: number[] = [];
    if (this.query.trim().length > 0) {
      for (let i = 0; i < this.lines.length; i++) {
        const segs: TextSeg[] = this.segmentsOf(this.lines[i]);
        for (let j = 0; j < segs.length; j++) {
          if (segs[j].match) {
            matchLines.push(i);
            matchSegments.push(j);
          }
        }
      }
    }
    this.currentMatch = 0;
    this.matchLines = matchLines;
    this.matchSegments = matchSegments;
  }

  /** r751：该段是否为当前定位的匹配（蓝字区别于其他匹配的红字） */
  private isCurrentSegment(lineIdx: number, segIdx: number): boolean {
    return this.currentMatch >= 0 && this.currentMatch < this.matchLines.length &&
      this.matchLines[this.currentMatch] === lineIdx &&
      this.matchSegments[this.currentMatch] === segIdx;
  }

  /** r751：滚动定位到当前匹配所在行 */
  private locateMatch(): void {
    if (this.matchCount() === 0) {
      return;
    }
    this.lineScroller.scrollToIndex(this.matchLines[this.currentMatch], false, ScrollAlign.CENTER);
  }

  /** 匹配总数（不区分大小写，读 rebuildMatches 缓存） */
  private matchCount(): number {
    return this.matchLines.length;
  }

  /** 把一段文本按搜索词切成普通/匹配两段式（不区分大小写） */
  private segmentsOf(text: string): TextSeg[] {
    const q: string = this.query.trim();
    const segs: TextSeg[] = [];
    if (q.length === 0) {
      segs.push({ text: text, match: false });
      return segs;
    }
    const lower: string = text.toLowerCase();
    const needle: string = q.toLowerCase();
    let pos = 0;
    let idx: number = lower.indexOf(needle);
    while (idx >= 0) {
      if (idx > pos) {
        segs.push({ text: text.substring(pos, idx), match: false });
      }
      segs.push({ text: text.substring(idx, idx + needle.length), match: true });
      pos = idx + needle.length;
      idx = lower.indexOf(needle, pos);
    }
    if (pos < text.length) {
      segs.push({ text: text.substring(pos), match: false });
    }
    return segs;
  }

  /** 带搜索高亮的文本行。段数异常多（单字符搜超长行）时整行纯文本渲染，
   * 防一次性建几十万 Span 卡死；匹配计数与定位仍走缓存不受影响 */
  @Builder
  highlightedLine(line: string, lineIdx: number, fontSize: number) {
    if (this.segmentsOf(line).length > 4000) {
      Text(line).fontSize(fontSize).fontColor(Theme.text())
    } else {
      Text() {
        ForEach(this.segmentsOf(line), (seg: TextSeg, segIdx: number) => {
          Span(seg.text)
            .fontSize(fontSize)
            .fontColor(seg.match ?
              (this.isCurrentSegment(lineIdx, segIdx) ? '#006CFF' : '#D93025') : Theme.text())
            .fontWeight(seg.match ? FontWeight.Bold : FontWeight.Normal)
        })
      }
    }
  }

  private fontSize(): number {
    return FONT_SIZES[this.fontSizeIdx];
  }

  /** r751：HTML 实体转义（标题与正文都过，防下载文本里的脚本注入导出文件） */
  private escapeHtml(text: string): string {
    return text.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;').replace(/'/g, '&#39;');
  }

  /** r751：导出时分块读完整原文件（上限 16MB），不拿 512KB 预览冒充；
   * 读取不完整或期间大小变化直接抛错取消导出 */
  private readFullTextForExport(): string {
    const file: fs.File = fs.openSync(this.filePath, fs.OpenMode.READ_ONLY);
    try {
      const size: number = fs.statSync(this.filePath).size;
      if (size < 0 || size > this.exportMaxBytes) {
        throw new Error('文件大小异常或超过16MB导出上限');
      }
      const chunks: Uint8Array[] = [];
      let done: number = 0;
      while (done < size) {
        const want: number = Math.min(this.exportChunkBytes, size - done);
        const buf: ArrayBuffer = new ArrayBuffer(want);
        const read: number = readFully(file.fd, buf, want, done);
        if (read !== want) {
          throw new Error('文件读取不完整，已取消导出');
        }
        chunks.push(new Uint8Array(buf));
        done += read;
      }
      if (fs.statSync(this.filePath).size !== size) {
        throw new Error('读取期间文件大小发生变化，已取消导出');
      }
      const all: Uint8Array = new Uint8Array(size);
      let offset: number = 0;
      for (const chunk of chunks) {
        all.set(chunk, offset);
        offset += chunk.length;
      }
      return util.TextDecoder.create('utf-8').decodeToString(all);
    } finally {
      fs.closeSync(file);
    }
  }

  private saveAsHtml(): void {
    if (this.loading || this.loadFailed || this.filePath.length === 0) {
      promptAction.showToast({ message: '无法另存: 文件未成功读取' });
      return;
    }
    let fullText: string = '';
    try {
      fullText = this.readFullTextForExport();
    } catch (e) {
      promptAction.showToast({ message: `无法另存: ${(e as Error).message || ''}` });
      return;
    }
    const base: string = this.fileName.replace(/\.[^.]+$/, '');
    const safe: string = base.length > 0 ? base : `text_${Date.now()}`;
    const html: string = `<!DOCTYPE html>\n<html><head><meta charset="utf-8"><title>${this.escapeHtml(safe)}</title></head><body><pre>${this.escapeHtml(fullText)}</pre></body></html>`;
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      const path: string = MediaHelper.writeTextFile(ctx, `${safe}.html`, html);
      promptAction.showToast({ message: `已另存为 ${path}` });
    } catch (e) {
      promptAction.showToast({ message: `保存失败: ${(e as Error).message}` });
    }
  }

  build(): void {
    Column() {
      Row() {
        Text(this.fileName).fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text()).layoutWeight(1).maxLines(1)
        Button('另存为').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(() => {
          this.saveAsHtml();
        })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundEffect(Theme.glassEffect())}.padding({ left: 16, right: 16, top: 12, bottom: 12 }).width('100%')

      // 搜索 + 匹配计数 + 上一个/下一个
      Row({ space: 8 }) {
        Toggle({ type: ToggleType.Button, isOn: $$this.searchToggleOn }) {
          TextInput({ placeholder: '全文搜索', text: this.query }).height(40).width('100%')
            .backgroundColor(Color.Transparent).border({ width: 0 })
            .fontColor(Theme.text()).placeholderColor(Theme.muted())
            .onChange((v: string) => {
              this.query = v;
              this.rebuildMatches();
            })
        }.layoutWeight(1).height(40).borderRadius(20)
        .selectedColor(Color.Transparent).backgroundColor(Color.Transparent)
        .systemMaterial(Theme.barMaterial())
        .onChange(() => { this.searchToggleOn = false; })
        .priorityGesture(PanGesture({ fingers: 1, direction: PanDirection.Horizontal, distance: 12 }))
        Text(this.query.trim().length > 0 ? `${this.matchCount()} 处` : '')
          .fontSize(12).fontColor(Theme.muted())
        Button('上一个').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(() => {
          const n: number = this.matchCount();
          if (n > 0) {
            this.currentMatch = (this.currentMatch - 1 + n) % n;
            this.locateMatch();
          }
        })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundEffect(Theme.glassEffect())
        Button('下一个').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(() => {
          const n: number = this.matchCount();
          if (n > 0) {
            this.currentMatch = (this.currentMatch + 1) % n;
            this.locateMatch();
          }
        })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundEffect(Theme.glassEffect())}.padding({ left: 16, right: 16, bottom: 8 })

      Row({ space: 8 }) {
        Text(`字号 ${this.fontSize()}sp`).fontSize(14).fontColor(Theme.text())
        Button('A-').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(() => {
          if (this.fontSizeIdx > 0) {
            this.fontSizeIdx--;
          }
        })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundEffect(Theme.glassEffect())
        Button('A+').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(() => {
          if (this.fontSizeIdx < FONT_SIZES.length - 1) {
            this.fontSizeIdx++;
          }
        })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundEffect(Theme.glassEffect())
        Blank()
        Button(this.wrap ? '换行：开' : '换行：关').border({ width: 1, color: this.wrap ? Theme.accent() : Theme.controlBorder() }).fontColor(this.wrap ? Theme.accent() : Theme.muted()).padding({ left: 18, right: 18 }).onClick(() => {
          this.wrap = !this.wrap;
        })/* r819 内容区假挂载删，统一玻璃回落 */
      }.padding({ left: 16, right: 16, bottom: 8 })

      if (this.loading) {
        Text('加载中…').fontSize(14).fontColor(Theme.muted()).padding(16)
      } else {
        // r751：按行 List 虚拟化渲染（换行开=行内折行，关=行内横滚看长行），
        // 不再整篇一个 Text / 一次性建全部行
        List({ scroller: this.lineScroller }) {
          ForEach(this.lines, (line: string, lineIdx: number) => {
            ListItem() {
              if (this.wrap) {
                this.highlightedLine(line, lineIdx, this.fontSize())
              } else {
                Scroll() {
                  this.highlightedLine(line, lineIdx, this.fontSize())
                }.scrollable(ScrollDirection.Horizontal).scrollBar(BarState.Off)
              }
            }
          }, (line: string, lineIdx: number) => `${lineIdx}`)
        }.layoutWeight(1).width('100%').padding(16).alignListItem(ListItemAlign.Start)
      }
    }.padding({ top: Immersive.statusBarHeightVp, bottom: Immersive.navBarHeightVp }).width('100%').height('100%').backgroundColor(Theme.background())
  }
}
