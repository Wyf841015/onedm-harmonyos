/**
 * 运行日志页（r99 新增）
 * 真机上调不出 hilog，也不方便连 PC：这里直接把应用内存里那份日志缓冲显示出来，
 * 支持复制全部 / 清空 / 自动刷新。排查“播放器为什么一直缓冲”“哪个请求被广告拦截拦了”时看这里。
 */
import pasteboard from '@ohos.pasteboard';
import promptAction from '@ohos.promptAction';
import common from '@ohos.app.ability.common';
import { getRecentLogs, clearLogs, readPersistedLogText, LogEntry } from '../utils/Logger';
import { CrashRecorder } from '../utils/CrashRecorder';
import { Immersive } from '../services/Immersive';
import { Theme } from '../services/Theme';
import { MediaHelper } from '../services/MediaHelper';
import { PublicDownloadDir } from '../services/PublicDownloadDir';
import { NavStore } from '../services/NavStore';
import { PageScrollers } from '../services/PageScrollers';
import { UiActivity } from '../utils/UiActivity';

/** r288 A6：HdsNavigation 目标页（原生标题栏给标题，返回走导航栈），不再是 @Entry 路由页 */
/** r537：列表只渲染最近这么多条——缓冲有 800 条，整表渲染 + 每 1.5 秒
 * 整表替换重排是滑动卡顿与文字重叠发花的来源；渲染截断只影响本页显示，
 * 复制全部 / 导出仍按全量口径（见 copyAll / exportLogs，各自现取全量） */
const LOG_RENDER_CAP: number = 300;

@Component
export struct Logs {
  @State logs: LogEntry[] = [];
  /** r848：进页转场期间只渲染 40 条，转场完再扩到全量，免首帧堵转场 */
  private renderCap: number = 40;
  /** r537：缓冲总条数（计数行显示这个，渲染列表只是它的最近一段） */
  @State totalCount: number = 0;
  @State autoRefresh: boolean = true;
  /** 最近一次导出的文件路径（空 = 没导过） */
  @State exportPath: string = '';
  @State exporting: boolean = false;
  @StorageProp('topInsetVp') topInsetVp: number = 48;
  /** r892：回前台信号——后台停掉的自动刷新靠它重启 */
  @StorageProp('appForegroundTick') @Watch('onAppForegroundTick') appForegroundTick: number = 0;
  private timerId: number = -1;
  /** r884：进页 450ms 扩容延时句柄，离页清理防死组件回调 */
  private expandTimerId: number = -1;
  /** r537：用户正在滚动/按住列表时暂停自动刷新（停稳后由 onScrollStop /
   * 触摸抬手补刷一次），免得刷新重排和手指抢同一帧 */
  private listScrolling: boolean = false;
  private listTouching: boolean = false;
  /** r884：上次已渲染的日志指纹（最新条 seq + 总数 + 渲染上限）——
   * refresh 无变化时直接返回，不整表替换数组。旧口径每 1.5 秒无条件
   * 赋值新数组触发整页重排，onScrollStop 又无条件 refresh，重排引发
   * 停稳事件再刷新成空转循环，停在日志页就卡死发烫（真机实证） */
  private lastHeadSeq: number = -2147483648;
  private lastTotal: number = -1;
  private lastRenderCap: number = -1;
  /** r884：滚动/按住期间被跳过的刷新，停稳/抬手时只补这一次 */
  private refreshPending: boolean = false;

  aboutToAppear(): void {
    // 崩溃记录也在这一份日志里（EntryAbility.onCreate 已把历史崩溃倒进缓冲；
    // 这里再兜一次，防止某些启动路径没走 onCreate）
    CrashRecorder.loadIntoMemory();
    this.refresh();
    this.expandTimerId = setTimeout(() => {
      this.expandTimerId = -1;
      this.renderCap = LOG_RENDER_CAP;
      this.refresh();
    }, 450);
    // Batch 优化第一轮：自动刷新关着就不起表（旧口径表照转、每拍
    // 只查标志空转唤醒，Batch 0 实测后台段仍在唤醒）
    if (this.autoRefresh) {
      this.startTimer();
    }
  }

  aboutToDisappear(): void {
    this.stopTimer();
    if (this.expandTimerId >= 0) {
      clearTimeout(this.expandTimerId);
      this.expandTimerId = -1;
    }
  }

  private onAppForegroundTick(): void {
    this.refresh();
    if (this.autoRefresh) {
      this.startTimer();
    }
  }

  private startTimer(): void {
    this.stopTimer();
    this.timerId = setInterval(() => {
      // r892：切后台停表（此前停在日志页挂后台每 1.5 秒唤醒），
      // 回前台经 appForegroundTick 重启并补刷一次
      if (!UiActivity.isForeground()) {
        this.stopTimer();
        return;
      }
      this.refresh();
    }, 1500);
  }

  private stopTimer(): void {
    if (this.timerId >= 0) {
      clearInterval(this.timerId);
      this.timerId = -1;
    }
  }

  private refresh(force: boolean = false): void {
    // r537：滚动/按住期间不刷新（定时器路径）；按钮等显式动作传 force
    if (!force && (this.listScrolling || this.listTouching)) {
      this.refreshPending = true;
      return;
    }
    this.refreshPending = false;
    // r249：取满缓冲（默认 800 条，以前只取 400 条，导出的文件也被卡在 400 条）
    const list: LogEntry[] = getRecentLogs();
    // r884：指纹未变（无新日志、总数与渲染上限都没变）不赋值——
    // 避免整表替换引发重排→onScrollStop→再刷新的空转循环
    const headSeq: number = list.length > 0 ? list[list.length - 1].seq : -2147483647;
    if (headSeq === this.lastHeadSeq && list.length === this.lastTotal &&
      this.renderCap === this.lastRenderCap) {
      return;
    }
    this.lastHeadSeq = headSeq;
    this.lastTotal = list.length;
    this.lastRenderCap = this.renderCap;
    this.totalCount = list.length;
    // 新的在最上面，方便一眼看到刚发生的事；r537：渲染只留最近一段
    this.logs = list.slice().reverse().slice(0, this.renderCap);
  }

  private copyAll(): void {
    const lines: string[] = [];
    // r537：复制全部仍是全量口径——现取满缓冲（getRecentLogs 本就是时间
    // 正序），不依赖渲染列表（那份只剩最近一段）
    for (const e of getRecentLogs()) {
      lines.push(`${e.time} ${e.level} ${e.msg}`);
    }
    const text: string = lines.join('\n');
    if (text.length === 0) {
      promptAction.showToast({ message: '还没有日志' });
      return;
    }
    try {
      const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      pasteboard.getSystemPasteboard().setData(data).then(() => {
        promptAction.showToast({ message: `已复制 ${lines.length} 条日志` });
      }).catch(() => {
        promptAction.showToast({ message: '复制失败' });
      });
    } catch (e) {
      promptAction.showToast({ message: `复制失败: ${(e as Error).message}` });
    }
  }

  /** 把当前日志写成 txt 并导出：优先系统“下载”目录，失败退到应用目录 */
  private async exportLogs(): Promise<void> {
    if (this.exporting) {
      return;
    }
    this.exporting = true;
    try {
      // r249：导出优先读落盘文件（崩之前的行也在里面，不再只导内存里那 400 条）；
      // 落盘文件读不到（第一次启动、还没记过日志）才退回内存里的行。
      let content: string = '';
      let lineCount: number = 0;
      const persisted: string = await readPersistedLogText();
      if (persisted.length > 0) {
        // r571：导出尾部优先——落盘文件可达 2MB，超 800 行只留最新 800 行，
        // 保证崩溃前最后一行必在导出里（旧口径全量导出，最新行埋在文件尾）。
        const allLines: string[] = persisted.split('\n')
          .filter((l: string): boolean => l.length > 0);
        const keptLines: string[] = allLines.length > 800
          ? allLines.slice(allLines.length - 800) : allLines;
        content = keptLines.join('\n');
        lineCount = keptLines.length;
      } else {
        const lines: string[] = [];
        // r537：兜底路径同 copyAll——现取全量，不用渲染截断后的列表
        for (const e of getRecentLogs()) {
          lines.push(`${e.time} ${e.level} ${e.msg}`);
        }
        if (lines.length === 0) {
          promptAction.showToast({ message: '还没有日志' });
          return;
        }
        content = lines.join('\n');
        lineCount = lines.length;
      }
      const context: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
      const d: Date = new Date();
      const stamp: string = `${d.getFullYear()}${this.pad2(d.getMonth() + 1)}${this.pad2(d.getDate())}-` +
        `${this.pad2(d.getHours())}${this.pad2(d.getMinutes())}${this.pad2(d.getSeconds())}`;
      const fileName: string = `onedm-log-${stamp}.txt`;
      // r164：先确立公共下载目录（手机走选择器 DOWNLOAD 模式取目录 URI 直接用），再写文件、复制过去；
      // 写文件本身也要走公共目录，确立失败就直接提示，不写沙箱。
      const base: string = await PublicDownloadDir.ensurePublicDirPath(context);
      // r751：系统下载目录不可用不再直接放弃——先写沙箱临时文件，
      // 再退到应用专属目录导出并如实提示（见下方回退分支）
      // r218：临时文件写沙箱（writeTextFileToSandbox），再由 exportToPublicDir 拷到公共目录；
      // 直接写公共目录再拷到同一位置，源和目标是同一个文件，TRUNC 会先把文件清成 0 字节，导出的就是空白日志。
      const src: string = MediaHelper.writeTextFileToSandbox(context, fileName, content);
      if (src.length === 0) {
        promptAction.showToast({ message: '写日志文件失败' });
        return;
      }
      let out: string = '';
      if (base.length > 0) {
        try {
          out = (await MediaHelper.exportToPublicDir(context, src, fileName)).path;
        } catch (e) {
          out = '';
        }
      }
      if (out.length > 0) {
        this.exportPath = out;
        promptAction.showToast({ message: `已导出 ${lineCount} 条日志到 ${out}` });
        return;
      }
      const sandbox: string = MediaHelper.exportToSandboxDir(context, src, fileName);
      this.exportPath = sandbox.length > 0 ? sandbox : src;
      promptAction.showToast({
        message: sandbox.length > 0
          ? '系统下载目录不可用，已导出到应用专属目录（文件管理器看不到）'
          : '系统下载目录不可用，导出失败，仅保留沙箱临时文件'
      });
    } catch (e) {
      promptAction.showToast({ message: `导出失败: ${(e as Error).message}` });
    } finally {
      this.exporting = false;
    }
  }

  private pad2(n: number): string {
    return n < 10 ? `0${n}` : `${n}`;
  }

  /** r424：日志计数行（原 build 内联行抽出）。inList=true 作 List 首部
   * 条目时去掉自有横向 padding（List padding 承担），余逐项不变 */
  @Builder
  private logsCountRow(inList: boolean) {
    Row({ space: 8 }) {
      Text('日志操作').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text()) // r873
      Blank()
      Text(`${this.totalCount} 条`).fontSize(12).fontColor(Theme.muted())
    }.width('100%').padding({ left: inList ? 0 : 16, right: inList ? 0 : 16, top: 12, bottom: 8 })
  }

  /** r424：导出按钮行（抽出理由同 logsCountRow） */
  @Builder
  private logsExportRow(inList: boolean) {
    Row({ space: 8 }) {
      Button(this.exporting ? '导出中…' : '导出为文件').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 8, right: 8 }).height(40).fontSize(13).layoutWeight(1)
        .enabled(!this.exporting)
        .onClick(() => {
          this.exportLogs();
        })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text()) /* r859 去实时模糊，保留半透明玻璃色 */
      Button('打开导出文件').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 8, right: 8 }).height(40).borderRadius(20).fontSize(13).layoutWeight(1)
        .enabled(this.exportPath.length > 0)
        .onClick(() => {
          if (this.exportPath.length > 0) {
            NavStore.push('TextViewer', { filePath: this.exportPath });
          }
        })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text()) /* r859 去实时模糊，保留半透明玻璃色 */
      Button(this.autoRefresh ? '自动刷新：开' : '自动刷新：关').border({ width: 1, color: this.autoRefresh ? Theme.accent() : Theme.controlBorder() }).padding({ left: 8, right: 8 }).height(40).fontSize(13).layoutWeight(1)
        .onClick(() => {
          this.autoRefresh = !this.autoRefresh;
          // 开→起表，关→停表（不再空转唤醒）；两种都立即刷一次
          if (this.autoRefresh) {
            this.startTimer();
          } else {
            this.stopTimer();
          }
          this.refresh(true);
        })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(this.autoRefresh ? Theme.accent() : Theme.muted()) /* r859 去实时模糊，保留半透明玻璃色 */}.padding({ left: inList ? 0 : 16, right: inList ? 0 : 16, bottom: 6 })
  }

  /** r424：复制/清空按钮行（抽出理由同 logsCountRow） */
  @Builder
  private logsCopyRow(inList: boolean) {
    Row({ space: 8 }) {
      Button('复制全部').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40).borderRadius(20).fontSize(14).onClick(() => {
        this.copyAll();
      })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text()) /* r859 去实时模糊，保留半透明玻璃色 */
      Button('清空').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40).borderRadius(20).fontSize(14).onClick(() => {
        clearLogs();
        // 崩溃记录文件也清掉，否则下次启动又会把旧的倒进来看起来没清干净
        CrashRecorder.clearFile();
        this.refresh(true);
        promptAction.showToast({ message: '已清空' });
      })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text()) /* r859 去实时模糊，保留半透明玻璃色 */
    }.padding({ left: inList ? 0 : 16, right: inList ? 0 : 16, bottom: 8 })
  }

  /** r424：导出路径行（抽出理由同 logsCountRow；显隐条件在调用点） */
  @Builder
  private logsExportPathRow(inList: boolean) {
      Text(`导出路径：${this.exportPath}`)
        .fontSize(11)
        .fontColor(Theme.muted())
        .copyOption(CopyOptions.LocalDevice)
        .padding({ left: inList ? 0 : 16, right: inList ? 0 : 16, bottom: 6 })
  }

  build(): void {
    Column() {
      // r424：占位与三行头部（计数/导出/复制）改住进 List 首部（见 List
      // 内注）；空态没有 List，三行仍在根列原样渲染（不滚动、无穿栏需求）
      if (this.logs.length === 0) {
        Column().width('100%').height(this.topInsetVp + 56)
        this.logsCountRow(false)
        this.logsExportRow(false)
        this.logsCopyRow(false)
        if (this.exportPath.length > 0) {
          this.logsExportPathRow(false)
        }
      }








      if (this.logs.length === 0) {
        Text('还没有日志。先去浏览一下网页/抓一次，再回来看。')
          .fontSize(13).fontColor(Theme.muted()).padding(16).layoutWeight(1)
      } else {
        List({ space: 6, scroller: PageScrollers.logs }) {
          // r424：栏高占位 + 计数行 + 两行按钮 + 导出路径行作 List 首部
          // 条目（HomeTab r422 同式）——滚动时头部随列表滑走、日志行钻
          // 到宿主标题栏下成为渐变模糊的作用面（r423 根列形态实测无此效）
          ListItem() {
            Column().width('100%').height(this.topInsetVp + 56)
          }
          ListItem() {
            this.logsCountRow(true)
          }
          ListItem() {
            this.logsExportRow(true)
          }
          ListItem() {
            this.logsCopyRow(true)
          }
          if (this.exportPath.length > 0) {
            ListItem() {
              this.logsExportPathRow(true)
            }
          }
          ListItem() {
            Text('日志内容').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text()).padding({ top: 8, bottom: 4 })
          }
          ForEach(this.logs, (e: LogEntry) => {
            ListItem() {
              Text(`${e.time} ${e.level} ${e.msg}`)
                .fontSize(12)
                .fontColor(e.level === 'E' ? '#D32F2F' : (e.level === 'W' ? '#EF6C00' : Theme.text()))
                .width('100%')
            }.padding({ top: 4, bottom: 4 })
            // r537：key 改条目自带发号（seq）——旧 key 含下标，新日志插到
            // 表头时全表下标平移、key 全变、所有行销毁重建（滑动中重叠
            // 发花）；seq 不随位置变，新行插入只增首行、旧行原地复用
          }, (e: LogEntry) => `${e.seq}`)
        }
        .layoutWeight(1)
        .padding({ left: 16, right: 16 })
        .scrollBar(BarState.Auto)
        // r537：滚动/按住期间 refresh() 自行跳过（见 refresh），停稳补刷
        .onScrollStart(() => {
          this.listScrolling = true;
        })
        .onScrollStop(() => {
          this.listScrolling = false;
          // r884：只补滚动期间被跳过的刷新，无待补不刷——无条件 refresh
          // 会与重排互相触发成空转循环
          if (this.refreshPending && !this.listTouching) {
            this.refresh();
          }
        })
        .onTouch((event: TouchEvent) => {
          if (event.type === TouchType.Down) {
            this.listTouching = true;
          } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
            this.listTouching = false;
            if (this.refreshPending && !this.listScrolling) {
              this.refresh();
            }
          }
        })
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(Theme.background())
    .padding({ bottom: 8 }) // r864 去底部灰色遮挡带
  }
}
