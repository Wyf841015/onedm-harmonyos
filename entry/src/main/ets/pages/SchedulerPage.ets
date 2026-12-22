/**
 * 定时下载管理页（原创实现）
 * 对应原 1DM 的定时任务：到指定时间自动开始下载（一次 / 每天重复）。
 * 从下载列表移到设置里，入口在 设置 → 其他 → 定时下载。
 * 注意：鸿蒙无 AlarmManager 等价物，定时靠应用在前台时每分钟轮询 + 启动时检查；
 * 应用被彻底杀掉后，到点不会自动执行，打开应用后会补执行。
 */
import promptAction from '@ohos.promptAction';
import { Scheduler, ScheduledTask } from '../services/Scheduler';
import { Theme } from '../services/Theme';
import { Immersive } from '../services/Immersive';
import { PageScrollers } from '../services/PageScrollers';
import { hostnameOf } from '../utils/UrlUtils';

@Component
export struct SchedulerPage {
  @State url: string = '';
  @State fileName: string = '';
  /** 已选执行时间（毫秒时间戳，0=未选）；点按钮弹系统日期时间选择器 */
  @State selectedAt: number = 0;
  @State repeatDaily: boolean = false;
  /** r751：提交中标记，防连点并发添加同一任务 */
  @State submitting: boolean = false;
  @State tasks: ScheduledTask[] = [];
  @StorageProp('topInsetVp') topInsetVp: number = 48;

  aboutToAppear(): void {
    this.refresh();
  }

  /** 执行时间展示：今天/明天打头，避免只看时刻误以为今天执行 */
  static describeRunAt(runAt: number): string {
    const target: Date = new Date(runAt);
    const now: Date = new Date();
    const startOfDay = (d: Date): number =>
      new Date(d.getFullYear(), d.getMonth(), d.getDate()).getTime();
    const dayDiff: number = Math.round((startOfDay(target) - startOfDay(now)) / 86400000);
    const hh: number = target.getHours();
    const mm: number = target.getMinutes();
    const timeLabel: string = `${hh}:${mm < 10 ? '0' : ''}${mm}`;
    if (dayDiff === 0) {
      return `今天 ${timeLabel} 执行`;
    }
    if (dayDiff === 1) {
      return `明天 ${timeLabel} 执行`;
    }
    return `${target.getMonth() + 1}月${target.getDate()}日 ${timeLabel} 执行`;
  }

  private refresh(): void {
    this.tasks = Scheduler.getInstance().getAllTasks();
  }




  /** r424：新增表单卡本体（原 build 内联卡抽出，代码逐项不变）。
   * inList=true 作 List 首部条目时去掉自有横向 margin（List padding
   * 承担），余逐项不变 */
  @Builder
  private schedulerFormCard(inList: boolean) {
    Column({ space: 12 }) {
      Text('新建定时任务').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text()) // r873
      TextInput({ placeholder: '下载链接（http/https 开头）', text: this.url }).backgroundColor(Theme.inputBg()).width('100%').enabled(!this.submitting)
        .onChange((value: string) => {
          this.url = value;
        })
      // 原三件挤一行：两个按钮各占约 110vp，时间框只剩约 90vp，
      // 占位文字被截成「时…」。改为时间+重复一行、添加按钮独占一行
      Row({ space: 12 }) {
        Button(this.selectedAt > 0 ? SchedulerPage.describeRunAt(this.selectedAt) : '选择时间')
          .enabled(!this.submitting)
          .layoutWeight(1)
          .height(40)
          .border({ width: 1, color: Theme.controlBorder() })
          .onClick(() => {
            this.openTimePicker();
          })
          /* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass())
          .fontColor(this.selectedAt > 0 ? Theme.text() : Theme.muted())
          .backgroundEffect(Theme.glassEffect())
        Button(this.repeatDaily ? '每天重复' : '仅一次').enabled(!this.submitting).border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40).flexShrink(0).onClick(() => {
          this.repeatDaily = !this.repeatDaily;
        })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundEffect(Theme.glassEffect())
      }.width('100%')
      TextInput({ placeholder: '文件名（空 = 自动）', text: this.fileName }).backgroundColor(Theme.inputBg()).width('100%').enabled(!this.submitting)
        .onChange((value: string) => {
          this.fileName = value;
        })
      Button('添加定时任务').enabled(!this.submitting).border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).width('100%').height(40).onClick(() => {
        this.addTask();
      })/* r819 内容区假挂载删，统一玻璃回落 */
      Text('到点自动开始下载；选的时间已过会自动顺延到明天并提示。应用在前台时每分钟检查一次；被杀掉后不会自动执行，打开应用后补执行。')
        .width('100%')
        .fontSize(12)
        .fontColor(Theme.muted())
    }.padding(12).backgroundColor(Theme.surface()).borderRadius(8)
    .margin({ left: inList ? 0 : 16, right: inList ? 0 : 16, bottom: 8 }).alignItems(HorizontalAlign.Start)
  }

  build(): void {
    Stack() {
      Column() {
        // r424：栏高占位改住进 List 首部（见 List 内注）；空态没有
        // List，占位仍在根列渲染（不滚动、无穿栏需求）
        if (this.tasks.length === 0) {
          Column().width('100%').height(this.topInsetVp + 56)
        }

        if (this.tasks.length === 0) {
          this.schedulerFormCard(false)
        }

        if (this.tasks.length === 0) {
          Text('暂无定时任务').padding(16).fontColor(Theme.text()).layoutWeight(1)
        } else {
          List({ space: 8, scroller: PageScrollers.scheduler }) {
            // r424：栏高占位 + 表单卡作 List 首部条目（HomeTab r422
            // 同式）——滚动时表单卡随列表滑走、任务卡钻到宿主标题栏下
            // 成为渐变模糊的作用面（r423 根列形态实测无此效）
            ListItem() {
              Column().width('100%').height(this.topInsetVp + 56)
            }
            ListItem() {
              this.schedulerFormCard(true)
            }
            ListItem() {
              Text('已安排任务').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text()).padding({ top: 8, bottom: 4 })
            }
            ForEach(this.tasks, (task: ScheduledTask) => {
              ListItem() {
                Column() {
                  Text(SchedulerPage.describeRunAt(task.runAt))
                    .fontSize(14)
                    .fontWeight(FontWeight.Bold)
                    .fontColor(Theme.text())
                  Text(task.url)
                    .width('100%')
                    .fontSize(12)
                    .fontColor(Theme.muted())
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                  Row() {
                    Text(task.repeat === 'daily' ? '每天重复' : '仅一次')
                      .fontSize(12)
                      .fontColor(Theme.muted())
                    Blank()
                    Toggle({ type: ToggleType.Switch, isOn: task.enabled })
                      .onChange(async (v: boolean) => {
                        await Scheduler.getInstance().setEnabled(task.id, v);
                        this.refresh();
                      })
                    Button('删除').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(32).fontSize(13).onClick(async () => {
                      await Scheduler.getInstance().removeTask(task.id);
                      this.refresh();
                    }).systemMaterial(Theme.material())
                  }
                }.width('100%').padding(12).backgroundColor(Theme.surface()).borderRadius(8)
                .alignItems(HorizontalAlign.Start)
              }
            })
          }.layoutWeight(1).padding({ left: 16, right: 16 })
        }
      }
    }.padding({ bottom: 8 }) // r864 去底部灰色遮挡带.backgroundColor(Theme.background())
  }

  /** 点「选择时间」弹系统日期时间选择器（与任务定时开始同口径）；
   * 选了已过的时间顺延次日并明确提示，按钮文案同步显示今天/明天 */
  private openTimePicker(): void {
    const now: Date = new Date();
    const initial: Date = this.selectedAt > now.getTime()
      ? new Date(this.selectedAt)
      : new Date(now.getTime() + 5 * 60 * 1000);
    DatePickerDialog.show({
      start: now,
      selected: initial,
      showTime: true,
      useMilitaryTime: true,
      onDateAccept: (value: Date) => {
        let at: number = value.getTime();
        if (at <= Date.now()) {
          at += 24 * 60 * 60 * 1000;
          this.selectedAt = at;
          promptAction.showToast({
            message: `所选时间已过，将于${SchedulerPage.describeRunAt(at)}`
          });
          return;
        }
        this.selectedAt = at;
      }
    });
  }

  /** 新建定时任务：按选择器选定的日期时间到点自动开始下载。
   * r751：submitting 防重 + 输入快照（成功只清未被改动的输入框）；
   * 链接除协议前缀外还要 hostnameOf 解析出有效主机；
   * Scheduler.addTask 未加载会抛错，这里 catch 提示（第 3 批顺延项） */
  private async addTask(): Promise<void> {
    if (this.submitting) {
      return;
    }
    const urlInput: string = this.url;
    const fileNameInput: string = this.fileName;
    const selectedInput: number = this.selectedAt;
    const url: string = urlInput.trim();
    if ((!url.startsWith('http://') && !url.startsWith('https://')) ||
      hostnameOf(url).length === 0) {
      promptAction.showToast({ message: '请输入有效的 http(s) 下载链接' });
      return;
    }
    if (selectedInput <= 0) {
      promptAction.showToast({ message: '请先点「选择时间」选执行时间' });
      return;
    }
    // 选完到提交之间时间可能已过：顺延次日并明说
    // （真机实证：设已过时刻被顺延次日，用户等不到以为没反应）
    let targetAt: number = selectedInput;
    const rolledToTomorrow: boolean = targetAt <= Date.now();
    if (rolledToTomorrow) {
      targetAt += 24 * 60 * 60 * 1000;
    }
    this.submitting = true;
    try {
      await Scheduler.getInstance().addTask(url, fileNameInput.trim(), targetAt,
        this.repeatDaily ? 'daily' : 'once');
      promptAction.showToast({
        message: rolledToTomorrow
          ? `所选时间已过，将于${SchedulerPage.describeRunAt(targetAt)}下载`
          : `已安排${SchedulerPage.describeRunAt(targetAt)}下载`
      });
      if (this.url === urlInput) {
        this.url = '';
      }
      if (this.fileName === fileNameInput) {
        this.fileName = '';
      }
      if (this.selectedAt === selectedInput) {
        this.selectedAt = 0;
      }
      this.refresh();
    } catch (e) {
      promptAction.showToast({ message: `定时失败: ${(e as Error).message || ''}` });
    } finally {
      this.submitting = false;
    }
  }
}
